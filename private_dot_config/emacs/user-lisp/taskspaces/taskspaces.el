;;; taskspaces.el --- Work tasks with isolated editor state -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "31.1"))
;; Keywords: convenience, outlines, vc
;; Version: 0.3

;;; Commentary:

;; Org headings are the source of truth for work tasks.  A task is a work-tagged
;; heading with a stable Org ID.  The running Org clock identifies the active
;; task; taskspaces add worktrees, buffers, terminals, and layouts.

;;; Code:

(require 'seq)
(require 'subr-x)

(require 'org)
(require 'org-agenda)
(require 'org-capture)
(require 'org-id)
(require 'org-clock)

(defvar consult-buffer-list-function)

(declare-function org-clocking-p "org")
(declare-function org-clock-out "org")
(declare-function org-clock-in "org")

(defgroup taskspaces nil
  "Work tasks with their own worktrees, buffers, and layouts."
  :group 'convenience)

(defvar taskspaces-active nil
  "Stable Org ID of the clocked-in task, or nil.")

(defcustom taskspaces-task-state-changed-hook nil
  "Hook run after `taskspaces-active` changes.
Each function receives the new task ID and the previous task ID."
  :type 'hook
  :group 'taskspaces)

(defcustom taskspaces-cleanup-taskspace-hook nil
  "Hook run to clean isolation state for a removed task ID.
Each function receives the task ID."
  :type 'hook
  :group 'taskspaces)

(defcustom taskspaces-known-taskspace-id-functions nil
  "Functions used to discover IDs owned by taskspace extensions.
Each function receives no arguments and must return a list of task IDs."
  :type '(repeat function)
  :group 'taskspaces)

(defcustom taskspaces-buffer-owner-functions nil
  "Functions used to determine a task ID from a buffer.
Each function receives a buffer and may return a task ID, :shared, or nil."
  :type '(repeat function)
  :group 'taskspaces)

(defcustom taskspaces-buffer-tag-hook nil
  "Hook run after a buffer changes major mode.
Each function receives the buffer to inspect and may tag it for a task."
  :type 'hook
  :group 'taskspaces)

(defun taskspaces--run-extension-hook (hook &rest args)
  "Run HOOK safely, passing ARGS to each extension function.
An extension error is reported and does not prevent later extensions."
  (apply
   #'run-hook-wrapped
   hook
   (lambda (function &rest function-args)
     (condition-case err
         (apply function function-args)
       (error
        (message "Taskspaces extension %S failed: %s"
                 function
                 (error-message-string err))))
     nil)
   args))

(defun taskspaces--extension-result-ids (functions)
  "Run each function in FUNCTIONS safely and return its task IDs."
  (let ((ids nil))
    (dolist (function functions)
      (condition-case err
          (setq ids
                (append ids
                        (delq nil
                              (mapcar (lambda (id)
                                        (and (stringp id) id))
                                      (or (funcall function) nil)))))
        (error
         (message "Taskspaces extension %S failed: %s"
                  function
                  (error-message-string err)))))
    ids))

(defun taskspaces--extension-buffer-owner (buffer)
  "Return an extension-defined owner for BUFFER, or nil."
  (catch 'taskspaces-owner
    (dolist (function taskspaces-buffer-owner-functions)
      (condition-case err
          (let ((owner (funcall function buffer)))
            (when owner
              (throw 'taskspaces-owner owner)))
        (error
         (message "Taskspaces extension %S failed: %s"
                  function
                  (error-message-string err)))))
    nil))

(defcustom taskspaces-taskspace-directory (expand-file-name "~/Work/taskspaces/")
  "Directory containing one live taskspace per stable task ID."
  :type 'directory)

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

(defun taskspaces--buffer-owner (buffer)
  "Return the stable task ID owning BUFFER, or nil if it is shared."
  (pcase (buffer-local-value 'taskspaces--owner buffer)
    (:shared nil)
    ('nil
     (or (taskspaces--extension-buffer-owner buffer)
         (let* ((directory
                 (or (buffer-local-value 'buffer-file-name buffer)
                     (buffer-local-value 'default-directory buffer)))
                (owner (taskspaces--directory-owner directory)))
           owner)))
    (owner owner)))

(defun taskspaces--buffer-visible-p (buffer)
  "Return non-nil if BUFFER is shared or belongs to the active task."
  (let ((owner (taskspaces--buffer-owner buffer)))
    (or (null owner) (equal owner taskspaces-active))))

(defun taskspaces--buffer-list ()
  "Return `buffer-list' without other tasks' buffers."
  (seq-filter #'taskspaces--buffer-visible-p (buffer-list)))

(defun taskspaces--tag-application-buffer ()
  "Let extensions tag the newly created application buffer."
  (taskspaces--run-extension-hook
   'taskspaces-buffer-tag-hook (current-buffer)))

(add-hook 'after-change-major-mode-hook #'taskspaces--tag-application-buffer)

(modify-all-frames-parameters
 '((buffer-predicate . taskspaces--buffer-visible-p)))

(with-eval-after-load 'consult
  (setq consult-buffer-list-function #'taskspaces--buffer-list))

;;;; State and lifecycle

(defun taskspaces--activate (id)
  "Activate stable task ID, or deactivate with nil."
  (let ((previous taskspaces-active))
    (setq taskspaces-active id)
    (taskspaces--run-extension-hook
     'taskspaces-task-state-changed-hook id previous)))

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

;;;; Archive cleanup

(defun taskspaces--known-taskspace-ids ()
  "Return task IDs reported by core and isolation extensions."
  (let ((ids nil))
    (setq ids
          (append ids
                  (taskspaces--extension-result-ids
                   taskspaces-known-taskspace-id-functions)))
    (when taskspaces-active
      (push taskspaces-active ids))
    (dolist (buffer (buffer-list))
      (when-let* ((owner (taskspaces--buffer-owner buffer)))
        (push owner ids)))
    (delete-dups (delq nil ids))))

(defun taskspaces--destroy-taskspace (id)
  "Destroy live buffers and ask isolation extensions to clean task ID."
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
    (taskspaces--run-extension-hook
     'taskspaces-cleanup-taskspace-hook id)))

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

(require 'taskspaces-layout)
(require 'taskspaces-project)
(require 'taskspaces-terminal)

(provide 'taskspaces)
;;; taskspaces.el ends here
