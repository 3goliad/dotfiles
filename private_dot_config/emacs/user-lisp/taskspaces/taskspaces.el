;;; taskspaces.el --- Work tasks with isolated editor state -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "31.1"))
;; Keywords: convenience, outlines, vc
;; Version: 0.3

;;; Commentary:

;; Taskspaces provide isolated workspaces for Org mode TODO items.
;;
;; A task is a TODO heading that can be reached from Org agenda files, carries
;; the inherited or local :work: tag, and has a non-empty Org ID property.
;; The stable Org ID identifies the task and the directory reserved for its
;; taskspace.
;;
;; One task is global at a time: it is the current task and its associated TODO
;; item.  Taskspace modules isolate layouts, projects, terminals, and buffers
;; around that global state while shared resources remain available.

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
  "Hook run to clean isolation state absent from the Org agenda.
Each function receives the list of task IDs that are currently present."
  :type 'hook
  :group 'taskspaces)

(defcustom taskspaces-buffer-owner-functions nil
  "Functions used to determine a task ID from a buffer.
Each function receives a buffer and may return a task ID, :shared, or nil."
  :type '(repeat function)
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
  "Directory containing the work resources for tasks.
Each stable Org task ID has a subdirectory below this directory."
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
                :outline-path (org-get-outline-path t)))))))

(defun taskspaces--work-task-records ()
  "Return work task records from Org agenda files."
  (delq nil
        (org-map-entries
         #'taskspaces--task-record-at-point
         "+work"
         'agenda)))

(defun taskspaces--present-task-ids ()
  "Return stable IDs present in Org agenda files."
  (mapcar (lambda (record) (plist-get record :id))
          (taskspaces--work-task-records)))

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
         (outline (plist-get record :outline-path))
         (context (when (> (length outline) 1)
                    (concat "[" (string-join (butlast outline) "/") "] ")))
         (issue-label (if (and issue (not (string-empty-p issue)))
                          (format "%s " issue)
                        "")))
    (format "%s%s%s [%s]"
            (or context "")
            issue-label
            title
            state)))

(defun taskspaces--read-task-id (prompt &optional exclude)
  "Read a task ID with PROMPT, optionally excluding EXCLUDE."
  (let ((candidates nil))
    (dolist (record (taskspaces--work-task-records))
      (let ((id (plist-get record :id)))
        (when (not (equal id exclude))
          (push (cons (taskspaces--candidate-label record) id) candidates))))
    (setq candidates (nreverse candidates))
    (unless candidates
      (user-error "No work tasks; use M-x taskspaces-new-task"))
    (let* ((choice (completing-read prompt candidates nil t))
           (id (cdr (assoc choice candidates))))
      (or id (user-error "Unknown task: %s" choice)))))

(defun taskspaces--goto-task-id (id)
  "Visit the heading with stable work-task ID."
  (unless (taskspaces--task-record-by-id id)
    (user-error "Unknown work task: %s" id))
  (org-id-goto id))

;;; Task capture

(with-eval-after-load 'org-capture
  (add-to-list
   'org-capture-templates
   '("w" "Work task" entry
     (file taskspaces-task-file)
     "* TODO %^{Task title} :work:\n:PROPERTIES:\n:ID: %(org-id-new)\n:ISSUE: %^{Issue identifier (optional)}\n:END:\n** Resources\n\n** Notes\n"
     :unnarrowed t
     :jump-to-captured t)))

;;;###autoload
(defun taskspaces-new-task ()
  "Capture a new work task in `taskspaces-task-file'."
  (interactive)
  (org-capture nil "w"))

;;;###autoload
(defun taskspaces-taskify-heading ()
  "Make the TODO heading at point a work task."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Point is not in an Org TODO heading"))
  (org-back-to-heading t)
  (unless (and (org-at-heading-p)
               (org-get-todo-state))
    (user-error "Point is not under a TODO heading"))
  (org-toggle-tag "work" 'on)
  (let ((id (org-entry-get nil "ID")))
    (unless (and id (not (string-empty-p id)))
      (org-entry-put nil "ID" (org-id-new))))
  (org-align-tags)
  (save-buffer)
  (taskspaces--task-record-at-point))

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

(defun taskspaces--buffer-owner (buffer)
  "Return the stable task ID owning BUFFER, or nil if it is shared."
  (or (taskspaces--extension-buffer-owner buffer)
      (let* ((directory
              (or (buffer-local-value 'buffer-file-name buffer)
                  (buffer-local-value 'default-directory buffer)))
             (owner (taskspaces--directory-owner directory)))
        owner)))

(defun taskspaces--buffer-visible-p (buffer)
  "Return non-nil if BUFFER is shared or belongs to the active task."
  (let ((owner (taskspaces--buffer-owner buffer)))
    (or (null owner) (equal owner taskspaces-active))))

(defun taskspaces--buffer-list ()
  "Return `buffer-list' without other tasks' buffers."
  (seq-filter #'taskspaces--buffer-visible-p (buffer-list)))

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

(defun taskspaces--after-clock-out ()
  "Save owned buffers and synchronize the taskspace after Org clocks out."
  (let ((id taskspaces-active))
    (save-some-buffers
     nil (lambda ()
           (equal (taskspaces--buffer-owner (current-buffer)) id)))
    (taskspaces--sync-active-taskspace)))

(add-hook 'org-clock-in-hook #'taskspaces--sync-active-taskspace)
(add-hook 'org-clock-out-hook #'taskspaces--after-clock-out)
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
        (save-excursion
          (taskspaces--goto-task-id id)
          (org-clock-in nil))
        (let ((record (taskspaces--clocked-task-record)))
          (message "%s"
                   (if record
                       (taskspaces--candidate-label record)
                     "No active task")))))))

;;;###autoload
(defun taskspaces-deactivate ()
  "Deactivate the global task by clocking it out."
  (interactive)
  (taskspaces--require-active)
  (org-clock-out nil t))

;;;; Archive cleanup

(defun taskspaces--cleanup-taskspaces ()
  "Destroy live taskspaces absent from Org agenda files."
  (let ((present (taskspaces--present-task-ids)))
    (when (and taskspaces-active
               (not (member taskspaces-active present)))
      (if (and (org-clocking-p)
               (equal (plist-get (taskspaces--clocked-task-record) :id)
                      taskspaces-active))
          (org-clock-out nil t)
        (taskspaces--sync-active-taskspace)))
    (dolist (buffer (buffer-list))
      (when-let* ((owner (taskspaces--buffer-owner buffer)))
        (unless (member owner present)
          (kill-buffer buffer))))
    (taskspaces--run-extension-hook
     'taskspaces-cleanup-taskspace-hook present)))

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
  "Return a global-task or outline-context prefix for an agenda entry."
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
