;;; taskspaces.el --- Work tasks with isolated editor state -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "31.1"))
;; Keywords: convenience, outlines, vc
;; Version: 0.3

;;; Commentary:

;; Org headings are the source of truth for work tasks.  A task is a work-tagged
;; heading with a stable Org ID.  The running Org clock identifies the active
;; task; taskspaces add worktrees, buffers, terminals, and layouts.

;;; Code:

(require 'project)
(require 'seq)
(require 'subr-x)

(require 'org)
(require 'org-agenda)
(require 'org-capture)
(require 'org-id)
(require 'org-clock)

(defvar consult-buffer-list-function)
(defvar ghostel--process)

(declare-function ghostel-create "ghostel")
(declare-function org-clocking-p "org")
(declare-function org-clock-out "org")
(declare-function org-clock-in "org")

(defgroup taskspaces nil
  "Work tasks with their own worktrees, buffers, and layouts."
  :group 'convenience)

(defvar taskspaces-active nil
  "Stable Org ID of the clocked-in task, or nil.")

(defvar taskspaces--layouts (make-hash-table :test #'equal)
  "Window configurations keyed by stable task Org ID.")

(defcustom taskspaces-taskspace-directory (expand-file-name "~/Work/taskspaces/")
  "Directory containing one live taskspace per stable task ID."
  :type 'directory)

(defcustom taskspaces-checkout-directory (expand-file-name "~/Work/")
  "Directory whose layout task worktree paths mirror."
  :type 'directory)

(defcustom taskspaces-application-modes
  '(ghostel-mode eshell-mode shell-mode term-mode compilation-mode)
  "Modes whose non-file buffers belong to the task active when they start."
  :type '(repeat symbol))

;;;; Task records

(defcustom taskspaces-task-file (expand-file-name "~/Work/org/tasks.org")
  "Canonical Org file used for capturing new work tasks."
  :type 'file)

(defun taskspaces--work-tag-p ()
  "Return non-nil if the heading at point inherits the work tag."
  (and (member "work" (org-get-tags nil nil)) t))

(defun taskspaces--task-record-at-point ()
  "Return task metadata for the work TODO heading at point."
  (save-excursion
    (when (and (derived-mode-p 'org-mode)
               (org-at-heading-p))
      (org-back-to-heading t)
      (let* ((id (org-entry-get nil "ID"))
             (issue (org-entry-get nil "ISSUE"))
             (title (string-trim (org-get-heading t t t t)))
             (state (org-get-todo-state)))
        (when (and id
                   (not (string-empty-p id))
                   (taskspaces--work-tag-p)
                   state)
          (list :id id
                :issue issue
                :title (if (string-empty-p title)
                           (or issue id)
                         title)
                :state state
                :blocker (org-entry-get nil "BLOCKER")
                :outline-path (org-get-outline-path t)))))))

(defun taskspaces--active-task-records ()
  "Return work task records from Org agenda files."
  (delq nil
        (org-map-entries
         #'taskspaces--task-record-at-point
         "+work"
         'agenda)))

(defun taskspaces--present-task-ids ()
  "Return stable IDs present in Org agenda files."
  (mapcar (lambda (record) (plist-get record :id))
          (taskspaces--active-task-records)))

(defun taskspaces--task-record-by-id (id)
  "Return the work task record for stable ID, or nil."
  (when (and id (not (string-empty-p id)))
    (let ((location (org-id-find id)))
      (when location
        (let ((file (car location))
              (position (cdr location)))
          (with-current-buffer (find-file-noselect file)
            (save-excursion
              (save-restriction
                (widen)
                (goto-char position)
                (taskspaces--task-record-at-point)))))))))

(defun taskspaces--clocked-task-record ()
  "Return the work task for the running Org clock."
  (when (and (org-clocking-p)
             (markerp org-clock-hd-marker)
             (marker-buffer org-clock-hd-marker))
    (with-current-buffer (marker-buffer org-clock-hd-marker)
      (save-excursion
        (save-restriction
          (widen)
          (goto-char org-clock-hd-marker)
          (taskspaces--task-record-at-point))))))

(defun taskspaces--candidate-label (record)
  "Return the switcher label for TASK RECORD."
  (let* ((title (plist-get record :title))
         (issue (plist-get record :issue))
         (state (plist-get record :state))
         (blocker (plist-get record :blocker))
         (outline (plist-get record :outline-path))
         (context (when (> (length outline) 1)
                    (concat "[" (string-join (butlast outline) "/") "] ")))
         (issue-label (if (and issue (not (string-empty-p issue)))
                          (format "%s " issue)
                        "")))
    (format "%s%s%s [%s]%s"
            (or context "")
            issue-label
            title
            state
            (if (and blocker (not (string-empty-p blocker)))
                (format ": %s" blocker)
              ""))))

(defun taskspaces--read-task-id (prompt &optional exclude)
  "Read a task ID with PROMPT, optionally excluding EXCLUDE."
  (let ((candidates nil))
    (dolist (record (taskspaces--active-task-records))
      (let ((id (plist-get record :id)))
        (when (not (equal id exclude))
          (push (cons (taskspaces--candidate-label record) id) candidates))))
    (setq candidates (nreverse candidates))
    (unless candidates
      (user-error "No active work tasks; use M-x taskspaces-new-task"))
    (let* ((choice (completing-read prompt candidates nil t))
           (id (cdr (assoc choice candidates))))
      (or id (user-error "Unknown task: %s" choice)))))

(defun taskspaces--goto-task-id (id)
  "Visit the heading with stable work-task ID."
  (unless (taskspaces--task-record-by-id id)
    (user-error "Unknown work task: %s" id))
  (org-id-goto id))

;;;; Capture

(defun taskspaces--goto-capture-parent ()
  "Position the child capture target at its selected parent."
  (let* ((id (org-capture-get :taskspaces-parent-id))
         (location (and id (org-id-find id))))
    (unless (and id (taskspaces--task-record-by-id id))
      (user-error "Unknown work task parent: %s" id))
    (pcase location
      (`(,file . ,position)
       (set-buffer (find-file-noselect file))
       (widen)
       (goto-char position)
       (org-back-to-heading t)))))

(with-eval-after-load 'org-capture
  (add-to-list
   'org-capture-templates
   '("w" "Work task" entry
     (file taskspaces-task-file)
     "* TODO %^{Task title} :work:\n:PROPERTIES:\n:ID: %(org-id-new)\n:ISSUE: %^{Issue identifier (optional)}\n:END:\n** Resources\n\n** Notes\n"
     :unnarrowed t
     :jump-to-captured t))
  (add-to-list
   'org-capture-templates
   '("c" "Linked child task" entry
     (file+function taskspaces-task-file taskspaces--goto-capture-parent)
     "* TODO %^{Child task title} :work:\n:PROPERTIES:\n:ID: %(org-id-new)\n:ISSUE: %^{Issue identifier (optional)}\n:END:\n** Resources\n\n** Notes\n"
     :unnarrowed t
     :jump-to-captured t)))

;;;###autoload
(defun taskspaces-new-task ()
  "Capture a new work task in `taskspaces-task-file'."
  (interactive)
  (org-capture nil "w"))

(defun taskspaces--current-task-reference ()
  "Return the current task ID, or prompt for a parent task."
  (save-excursion
    (save-restriction
      (widen)
      (let ((record (taskspaces--task-record-at-point)))
        (if record
            (plist-get record :id)
          (taskspaces--read-task-id "Add child to task: "))))))

;;;###autoload
(defun taskspaces-new-child-task ()
  "Capture a child task beneath the current or selected task."
  (interactive)
  (let ((parent-id (taskspaces--current-task-reference)))
    (org-capture-put :taskspaces-parent-id parent-id)
    (org-capture nil "c")))

;;;; Ownership

(defun taskspaces--require-active ()
  (or taskspaces-active
      (user-error "No active task; use M-x taskspaces-switch-task")))

(defun taskspaces--taskspace-root ()
  "Return the directory containing task workspaces."
  (file-name-as-directory (expand-file-name taskspaces-taskspace-directory)))

(defun taskspaces--task-directory (id)
  "Return the live taskspace directory for stable task ID."
  (file-name-as-directory
   (expand-file-name id (taskspaces--taskspace-root))))

(defun taskspaces--ensure-taskspace (id)
  "Create and return the taskspace directory for stable task ID."
  (let ((directory (taskspaces--task-directory id)))
    (make-directory directory t)
    (directory-file-name directory)))

(defun taskspaces--directory-owner (directory)
  "Return the stable task ID owning DIRECTORY, or nil."
  (when directory
    (let* ((root (taskspaces--taskspace-root))
           (directory (expand-file-name directory)))
      (when (string-prefix-p root directory)
        (car (split-string (substring directory (length root)) "/" t))))))

(defvar-local taskspaces--owner nil
  "Stable task ID owning this buffer, :shared, or nil to infer ownership.")
(put 'taskspaces--owner 'permanent-local t)

(defvar-local taskspaces--terminal nil
  "Non-nil in terminals created by `taskspaces-terminal'.")
(put 'taskspaces--terminal 'permanent-local t)

(defun taskspaces--buffer-owner (buffer)
  "Return the stable task ID owning BUFFER, or nil if it is shared."
  (pcase (buffer-local-value 'taskspaces--owner buffer)
    (:shared nil)
    ('nil
     (let* ((directory
             (or (buffer-local-value 'buffer-file-name buffer)
                 (buffer-local-value 'default-directory buffer)))
            (owner (taskspaces--directory-owner directory)))
       owner))
    (owner owner)))

(defun taskspaces--buffer-visible-p (buffer)
  "Return non-nil if BUFFER is shared or belongs to the active task."
  (let ((owner (taskspaces--buffer-owner buffer)))
    (or (null owner) (equal owner taskspaces-active))))

(defun taskspaces--buffer-list ()
  "Return `buffer-list' without other tasks' buffers."
  (seq-filter #'taskspaces--buffer-visible-p (buffer-list)))

(defun taskspaces--tag-application-buffer ()
  "Associate a newly created application buffer with the active task."
  (when (and (not buffer-file-name)
             (derived-mode-p taskspaces-application-modes))
    (setq taskspaces--owner (or taskspaces-active :shared))))

(add-hook 'after-change-major-mode-hook #'taskspaces--tag-application-buffer)

(modify-all-frames-parameters
 '((buffer-predicate . taskspaces--buffer-visible-p)))

(with-eval-after-load 'consult
  (setq consult-buffer-list-function #'taskspaces--buffer-list))

;;;; Switching and lifecycle

(defun taskspaces--hide-foreign-windows ()
  "Hide windows owned by tasks other than the active task."
  (dolist (window (window-list nil 'no-minibuf))
    (when (window-live-p window)
      (let ((buffer (ignore-errors (window-buffer window))))
        (unless (and buffer (taskspaces--buffer-visible-p buffer))
          (ignore-errors (switch-to-prev-buffer window))
          (when (window-live-p window)
            (let ((buffer (ignore-errors (window-buffer window))))
              (unless (and buffer (taskspaces--buffer-visible-p buffer))
                (if (and (window-parameter window 'window-side)
                         (window-live-p (window-main-window))
                         (not (eq window (window-main-window))))
                    (ignore-errors (delete-window window))
                  (when (window-live-p window)
                    (set-window-buffer window
                                       (get-scratch-buffer-create))))))))))))

(defun taskspaces--fresh-layout (id)
  "Create a fresh window layout for stable task ID."
  (let ((main (window-main-window)))
    (when (window-live-p main)
      (select-window main)))
  (dolist (window (window-list nil 'no-minibuf))
    (unless (or (not (window-live-p window))
                (eq window (selected-window)))
      (ignore-errors (delete-window window))))
  (let ((directory (taskspaces--ensure-taskspace id)))
    (switch-to-buffer (if (file-directory-p directory)
                          (dired-noselect directory)
                        (get-scratch-buffer-create))
                      nil t))
  (taskspaces--goto-task-id id)
  (org-fold-show-context)
  (org-fold-show-subtree))

(defun taskspaces--plain-layout ()
  "Select a plain layout with no active task."
  (let ((main (window-main-window)))
    (when (window-live-p main)
      (select-window main)))
  (dolist (window (window-list nil 'no-minibuf))
    (unless (or (not (window-live-p window))
                (eq window (selected-window)))
      (ignore-errors (delete-window window))))
  (switch-to-buffer (get-scratch-buffer-create) nil t))

(defun taskspaces--restore-layout (id layout)
  "Restore task ID's window LAYOUT if it is still valid.
Return non-nil if the layout was restored."
  (when (and layout
             (frame-live-p (window-configuration-frame layout)))
    (condition-case nil
        (let ((restored (set-window-configuration layout)))
          (if restored
              t
            (remhash id taskspaces--layouts)
            nil))
      (wrong-type-argument
       (remhash id taskspaces--layouts)
       nil))))

(defun taskspaces--activate (id)
  "Activate stable task ID, or deactivate with nil."
  (unless (equal taskspaces-active id)
    (puthash taskspaces-active (current-window-configuration)
             taskspaces--layouts)
    (setq taskspaces-active id))
  (if id
      (progn
        (taskspaces--ensure-taskspace id)
        (let ((layout (gethash id taskspaces--layouts)))
          (unless (taskspaces--restore-layout id layout)
            (taskspaces--fresh-layout id))))
    (let ((layout (gethash nil taskspaces--layouts)))
      (unless (taskspaces--restore-layout nil layout)
        (taskspaces--plain-layout))))
  (taskspaces--hide-foreign-windows))

(defun taskspaces--sync-active-taskspace ()
  "Synchronize the live taskspace with Org's running clock."
  (let ((record (taskspaces--clocked-task-record)))
    (taskspaces--activate (and record (plist-get record :id)))))

(add-hook 'org-clock-in-hook #'taskspaces--sync-active-taskspace)
(add-hook 'org-clock-out-hook #'taskspaces--sync-active-taskspace)
(add-hook 'org-clock-cancel-hook #'taskspaces--sync-active-taskspace)

(run-at-time 0 nil #'taskspaces--sync-active-taskspace)
(add-hook 'emacs-startup-hook #'taskspaces--sync-active-taskspace)

;;;###autoload
(defun taskspaces-show-task ()
  "Open the active task heading, or switch if no task is active."
  (interactive)
  (if taskspaces-active
      (taskspaces--goto-task-id taskspaces-active)
    (taskspaces-switch-task)))

(defun taskspaces--leave (prompt-for-blocker)
  "Clock out the active task and preserve its taskspace."
  (let ((id taskspaces-active))
    (when (org-clocking-p)
      (org-clock-out nil t))
    (when (not (org-clocking-p))
      (taskspaces--activate nil))
    (save-some-buffers
     nil (lambda ()
           (equal (taskspaces--buffer-owner (current-buffer)) id)))
    (when prompt-for-blocker
      (let ((record (taskspaces--task-record-by-id id)))
        (when (and record
                   (y-or-n-p
                    (format "Mark %s blocked? "
                            (or (plist-get record :issue) id))))
          (save-excursion
            (taskspaces--goto-task-id id)
            (let ((blocker
                   (string-trim
                    (read-string "Blocker (optional): "
                                 (org-entry-get nil "BLOCKER")))))
              (org-todo "WAIT")
              (if (string-empty-p blocker)
                  (org-entry-delete nil "BLOCKER")
                (org-entry-put nil "BLOCKER" blocker))
              (save-buffer))))))))

;;;###autoload
(defun taskspaces-switch-task ()
  "Switch taskspaces by clocking in a selected work task."
  (interactive)
  (let ((id (taskspaces--read-task-id
             "Switch to task: " taskspaces-active)))
    (let ((record (taskspaces--task-record-by-id id)))
      (unless record
        (user-error "Task is no longer active: %s" id))
      (if (equal id taskspaces-active)
          (message "Task is already active: %s"
                   (taskspaces--candidate-label record))
        (when taskspaces-active
          (taskspaces--leave t))
        (save-excursion
          (taskspaces--goto-task-id id)
          (org-clock-in nil))
        (let ((record (taskspaces--clocked-task-record)))
          (message "%s"
                   (if record
                       (taskspaces--candidate-label record)
                     "No active task")))))))

;;;###autoload
(defun taskspaces-close-task ()
  "Clock out and return to shared buffers."
  (interactive)
  (taskspaces--require-active)
  (taskspaces--leave nil))

;;;###autoload
(defun taskspaces-block-task ()
  "Mark the current work task WAIT and optionally record a BLOCKER."
  (interactive)
  (let* ((record (or (and taskspaces-active
                          (taskspaces--task-record-by-id taskspaces-active))
                     (save-excursion
                       (taskspaces--task-record-at-point))))
         (id (and record (plist-get record :id))))
    (unless id
      (user-error "Point is not in an active work task"))
    (when (and (org-clocking-p)
               (equal (plist-get (taskspaces--clocked-task-record) :id) id))
      (org-clock-out nil t))
    (save-excursion
      (taskspaces--goto-task-id id)
      (let ((blocker
             (string-trim
              (read-string "Blocker (optional): "
                           (org-entry-get nil "BLOCKER")))))
        (org-todo "WAIT")
        (if (string-empty-p blocker)
            (org-entry-delete nil "BLOCKER")
          (org-entry-put nil "BLOCKER" blocker))
        (save-buffer)))))

;;;###autoload
(defun taskspaces-unblock-task ()
  "Clear a task's BLOCKER and return it to TODO."
  (interactive)
  (let* ((id (if (and taskspaces-active
                      (taskspaces--task-record-by-id taskspaces-active))
                 taskspaces-active
               (let ((record (save-excursion
                               (taskspaces--task-record-at-point))))
                 (and record (plist-get record :id)))))
         (record (and id (taskspaces--task-record-by-id id))))
    (unless record
      (user-error "Point is not in an active work task"))
    (save-excursion
      (taskspaces--goto-task-id id)
      (org-entry-delete nil "BLOCKER")
      (org-todo "TODO")
      (save-buffer))))

;;;###autoload
(defun taskspaces-finish-task ()
  "Mark the current work task DONE and clock out if needed."
  (interactive)
  (let* ((record (save-excursion
                   (taskspaces--task-record-at-point)))
         (id (and record (plist-get record :id))))
    (unless id
      (setq id taskspaces-active)
      (setq record (and id (taskspaces--task-record-by-id id))))
    (unless record
      (user-error "Point is not in an active work task"))
    (when (and (org-clocking-p)
               (equal (plist-get (taskspaces--clocked-task-record) :id) id))
      (org-clock-out nil t))
    (save-excursion
      (taskspaces--goto-task-id id)
      (org-entry-delete nil "BLOCKER")
      (org-todo "DONE")
      (save-buffer))
    (message "Task done; use M-x taskspaces-archive-task to archive")))

;;;###autoload
(defun taskspaces-archive-task ()
  "Archive the current DONE task with Org's standard behavior."
  (interactive)
  (let* ((record (save-excursion
                   (taskspaces--task-record-at-point)))
         (id (and record (plist-get record :id))))
    (unless id
      (setq id taskspaces-active)
      (setq record (and id (taskspaces--task-record-by-id id))))
    (unless record
      (user-error "Point is not in an active work task"))
    (unless (save-excursion
              (taskspaces--goto-task-id id)
              (org-entry-is-done-p))
      (user-error "Finish the task before archiving it"))
    (save-excursion
      (taskspaces--goto-task-id id)
      (when (y-or-n-p
             "Archive this completed task subtree and tear down its taskspace? ")
        (org-archive-subtree)))))

;;;; Worktrees

(defun taskspaces--git-run (directory args)
  "Run git ARGS in DIRECTORY and return (STATUS . OUTPUT)."
  (let ((default-directory directory))
    (with-temp-buffer
      (cons (apply #'process-file "git" nil t nil args)
            (string-trim (buffer-string))))))

(defun taskspaces--git (directory &rest args)
  "Run git ARGS in DIRECTORY or signal a user-facing error."
  (pcase-let ((`(,status . ,output)
               (taskspaces--git-run directory args)))
    (unless (eq status 0)
      (user-error "git %s failed: %s" (string-join args " ") output))
    output))

(defun taskspaces--git-ok-p (directory &rest args)
  "Return non-nil if git ARGS succeed in DIRECTORY."
  (eq 0 (car (taskspaces--git-run directory args))))

(defun taskspaces--remote-default-branch (checkout)
  "Return the remote default branch for CHECKOUT."
  (let ((remote
         (cdr (taskspaces--git-run
               checkout
               (list "ls-remote" "--symref" "origin" "HEAD"))))
        (local
         (taskspaces--git-run
          checkout
          (list "symbolic-ref" "--short" "refs/remotes/origin/HEAD"))))
    (cond
     ((string-match "^ref: refs/heads/\\(.+\\)\tHEAD$" remote)
      (match-string 1 remote))
     ((eq (car local) 0)
      (string-remove-prefix
       "origin/"
       (cdr local)))
     (t (user-error "Cannot determine the default branch of origin")))))

(defun taskspaces--slug (title)
  "Convert TITLE to a branch-name slug."
  (string-trim
   (replace-regexp-in-string "[^[:alnum:]]+" "-"
                             (downcase title))
   "-+" "-+"))

(defun taskspaces--default-branch-name (id)
  "Return a default branch name for stable task ID."
  (let* ((record (taskspaces--task-record-by-id id))
         (issue (and record (plist-get record :issue)))
         (title (and record (plist-get record :title)))
         (slug (taskspaces--slug (or title id)))
         (prefix (if (and issue (not (string-empty-p issue)))
                     (concat issue "-")
                   "")))
    (if (string-empty-p slug)
        (or issue id)
      (concat prefix slug))))

(defun taskspaces--worktree-path (id checkout)
  "Return the task worktree path for ID mirroring CHECKOUT."
  (let* ((base (file-name-as-directory
                (expand-file-name taskspaces-checkout-directory)))
         (relative (if (string-prefix-p base checkout)
                       (substring checkout (length base))
                     "")))
    (when (string-empty-p relative)
      (setq relative
            (file-name-nondirectory
             (directory-file-name checkout))))
    (file-name-as-directory
     (expand-file-name relative (taskspaces--task-directory id)))))

(defun taskspaces--add-task-resource (id text)
  "Append TEXT to task ID's Resources section."
  (setq text (string-trim text))
  (when (string-empty-p text)
    (user-error "Cannot add an empty task resource"))
  (save-excursion
    (taskspaces--goto-task-id id)
    (org-back-to-heading t)
    (let* ((level (org-current-level))
           (subtree-end (save-excursion (org-end-of-subtree t t)))
           (resources nil))
      (save-excursion
        (goto-char (line-end-position))
        (while (and (not resources)
                    (re-search-forward
                     "^\\(\\*+\\)[ \t]+Resources[ \t]*$"
                     subtree-end t))
          (when (= (length (match-string-no-properties 1))
                   (1+ level))
            (setq resources (line-beginning-position)))))
      (if resources
          (save-excursion
            (goto-char resources)
            (let ((resources-end
                   (save-excursion (org-end-of-subtree t t))))
              (unless (re-search-forward (regexp-quote text)
                                         resources-end t)
                (goto-char resources-end)
                (skip-chars-backward "\n\t ")
                (insert "\n- " text))))
        (goto-char subtree-end)
        (unless (bolp)
          (insert "\n"))
        (insert (make-string (1+ level) ?*)
                " Resources\n- " text "\n"))
      (save-buffer))))

(defun taskspaces--create-worktree (id checkout path)
  "Create a worktree for task ID at PATH for CHECKOUT."
  (let* ((target (directory-file-name path))
         (branch
          (string-trim
           (read-string
            (format "Create %s on branch: "
                    (abbreviate-file-name target))
            (taskspaces--default-branch-name id)))))
    (unless (taskspaces--git-ok-p
             checkout "check-ref-format" "--branch" branch)
      (user-error "Invalid branch name: %s" branch))
    (make-directory (file-name-directory target) t)
    (if (taskspaces--git-ok-p
         checkout "show-ref" "--verify" "--quiet"
         (concat "refs/heads/" branch))
        (if (y-or-n-p
             (format "Branch %s exists; use it for the worktree? "
                     branch))
            (taskspaces--git checkout "worktree" "add" target branch)
          (user-error "Worktree not created"))
      (let ((base (taskspaces--remote-default-branch checkout)))
        (message "Fetching origin/%s..."  base)
        (taskspaces--git checkout "fetch" "origin" base)
        (taskspaces--git checkout "worktree" "add" "--no-track" "-b"
                         branch
                         target
                         (concat  "origin/" base))))
    (taskspaces--add-task-resource
     id
     (format "Worktree: %s (branch %s)"
             (abbreviate-file-name target)
             branch))
    (message "Created worktree %s" (abbreviate-file-name target))))

(defun taskspaces--checkout-roots ()
  "Return regular project checkout roots outside taskspaces."
  (let ((taskspaces (taskspaces--taskspace-root)))
    (seq-remove
     (lambda (root)
       (string-prefix-p taskspaces (expand-file-name root)))
     (mapcar (lambda (root)
               (file-name-as-directory (expand-file-name root)))
             (project-known-project-roots)))))

;;;###autoload
(defun taskspaces-switch-project (checkout)
  "Visit CHECKOUT's worktree for the clocked task, creating it if needed."
  (interactive
   (list (completing-read
          (if taskspaces-active
              (format "Project for %s: " taskspaces-active)
            "Project: ")
          (taskspaces--checkout-roots)
          nil t)))
  (let ((checkout (file-name-as-directory
                   (expand-file-name checkout))))
    (project-switch-project
     (if (not taskspaces-active)
         checkout
       (let ((path (taskspaces--worktree-path
                    taskspaces-active checkout)))
         (unless (file-directory-p path)
           (taskspaces--create-worktree
            taskspaces-active checkout path))
         path)))))

;;;; Archive cleanup

(defun taskspaces--known-taskspace-ids ()
  "Return task IDs that have live layouts or taskspace directories."
  (let ((ids nil))
    (maphash (lambda (id _layout)
               (when id (push id ids)))
             taskspaces--layouts)
    (when taskspaces-active
      (push taskspaces-active ids))
    (let ((root (taskspaces--taskspace-root)))
      (when (file-directory-p root)
        (dolist (name (directory-files root nil "\\`[^.]"))
          (when (file-directory-p (expand-file-name name root))
            (push name ids)))))
    (dolist (buffer (buffer-list))
      (when-let* ((owner (taskspaces--buffer-owner buffer)))
        (push owner ids)))
    (delete-dups (delq nil ids))))

(defun taskspaces--remove-task-worktrees (id)
  "Remove Git worktrees and files under task ID."
  (let* ((directory (taskspaces--task-directory id))
         (root (directory-file-name directory)))
    (when (file-directory-p directory)
      (dolist (git-marker
               (directory-files-recursively directory "\\`\\.git\\'" t))
        (let* ((worktree
                (if (file-directory-p git-marker)
                    (directory-file-name
                     (file-name-directory
                      (directory-file-name git-marker)))
                  (directory-file-name
                   (file-name-directory git-marker))))
               (base (file-name-as-directory
                      (expand-file-name taskspaces-checkout-directory)))
               (relative
                (when (string-prefix-p
                       (file-name-as-directory root)
                       worktree)
                  (substring
                   worktree
                   (length (file-name-as-directory root)))))
               (checkout
                (and relative
                     (expand-file-name relative base))))
          (when (and checkout
                     (file-directory-p checkout)
                     (taskspaces--git-ok-p checkout "rev-parse"
                                           "--git-dir"))
            (taskspaces--git-run
             checkout
             (list "worktree" "remove" "--force"
                   (directory-file-name worktree))))))
      (delete-directory directory t))))

(defun taskspaces--destroy-taskspace (id)
  "Destroy live buffers, layout, worktrees, and directory for task ID."
  (when id
    (when (equal taskspaces-active id)
      (when (and (org-clocking-p)
                 (equal (plist-get (taskspaces--clocked-task-record) :id)
                        id))
        (org-clock-out nil t))
      (taskspaces--activate nil))
    (dolist (buffer (buffer-list))
      (when (equal (taskspaces--buffer-owner buffer) id)
        (kill-buffer buffer)))
    (remhash id taskspaces--layouts)
    (taskspaces--remove-task-worktrees id)))

(defun taskspaces--cleanup-taskspaces ()
  "Destroy live taskspaces absent from Org agenda files."
  (let ((present (taskspaces--present-task-ids)))
    (dolist (id (taskspaces--known-taskspace-ids))
      (unless (member id present)
        (taskspaces--destroy-taskspace id)))))

(defun taskspaces--org-archive-hook ()
  "Clock out and schedule cleanup after a subtree is archived."
  (let* ((record (save-excursion
                   (org-back-to-heading t)
                   (taskspaces--task-record-at-point)))
         (id (and record (plist-get record :id))))
    (when (and id
               (org-clocking-p)
               (equal (plist-get (taskspaces--clocked-task-record) :id)
                      id))
      (org-clock-out nil t))
    (run-at-time 0 nil #'taskspaces--cleanup-taskspaces)))

(with-eval-after-load 'org-archive
  (add-hook 'org-archive-hook #'taskspaces--org-archive-hook))

;;;; Terminals

(defconst taskspaces--terminal-display
  '((display-buffer-reuse-window display-buffer-at-bottom)
    (window-height . 0.33)))

(defun taskspaces--terminal-buffer ()
  "Return the active task's live terminal buffer."
  (seq-find
   (lambda (buffer)
     (and (buffer-local-value 'taskspaces--terminal buffer)
          (equal (taskspaces--buffer-owner buffer) taskspaces-active)
          (process-live-p
           (ignore-errors
             (buffer-local-value 'ghostel--process buffer)))))
   (buffer-list)))

(defun taskspaces--terminal-directory ()
  "Return the directory in which to start or find the active terminal."
  (if (not taskspaces-active)
      default-directory
    (let ((project (project-current)))
      (if (and project
               (equal (taskspaces--directory-owner (project-root project))
                      taskspaces-active))
          (project-root project)
        (taskspaces--ensure-taskspace taskspaces-active)))))

;;;###autoload
(defun taskspaces-terminal (&optional new)
  "Summon or dismiss the active task terminal, or shared terminal.
With prefix argument NEW, create another terminal."
  (interactive "P")
  (let* ((buffer (unless new (taskspaces--terminal-buffer)))
         (window (and buffer (get-buffer-window buffer))))
    (cond
     (window (quit-window nil window))
     (buffer (pop-to-buffer buffer taskspaces--terminal-display))
     (t
      (require 'ghostel)
      (let ((default-directory (taskspaces--terminal-directory)))
        (with-current-buffer
            (ghostel-create
             (if taskspaces-active
                 (format "*ghostel %s*" taskspaces-active)
               "*ghostel*")
             taskspaces--terminal-display)
          (setq taskspaces--terminal t)))))))

;;;; Agenda

(defun taskspaces--agenda-prefix ()
  "Return an active or outline-context prefix for an agenda entry."
  (let* ((marker (or (get-text-property (point) 'org-hd-marker)
                     (get-text-property (point) 'org-marker)))
         (buffer (and marker (marker-buffer marker))))
    (if (and buffer marker)
        (with-current-buffer buffer
          (save-excursion
            (goto-char marker)
            (let* ((id (org-entry-get nil "ID"))
                   (record (taskspaces--task-record-at-point))
                   (outline (and record
                                 (plist-get record :outline-path))))
              (cond
               ((equal id taskspaces-active) "[ACTIVE] ")
               ((and outline (> (length outline) 1))
                (format "[%s] "
                        (string-join (butlast outline) "/")))
               (t "")))))
      "")))

(with-eval-after-load 'org-agenda
  (add-to-list
   'org-agenda-custom-commands
   '("W" "Work tasks"
     ((tags-todo "+work"))
     ((org-agenda-overriding-header "Work tasks")
      (org-agenda-prefix-format
       '((tags-todo . " %(taskspaces--agenda-prefix)")))))))

;;;###autoload
(defun taskspaces-agenda ()
  "Show work tasks grouped by state."
  (interactive)
  (org-agenda nil "W"))

(provide 'taskspaces)
;;; taskspaces.el ends here
