;;; taskspaces-layout.el --- Window layouts for taskspaces -*- lexical-binding: t; -*-

;;; Commentary:

;; Window-layout isolation for taskspaces.
;;
;; Layouts are preserved separately for the task that is global at a time.
;; Each layout records window state for the task's stable Org ID.  This module
;; neither identifies tasks nor changes the current global task.

;;; Code:

(require 'org)
(require 'org-fold)

(declare-function taskspaces--buffer-visible-p "taskspaces")
(declare-function taskspaces--ensure-taskspace "taskspaces")
(declare-function taskspaces--goto-task-id "taskspaces")

(defvar taskspaces--layouts (make-hash-table :test #'equal)
  "Window configurations keyed by stable task Org ID.")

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

(defun taskspaces--activate-layout (id previous)
  "Apply layout isolation for ID, preserving PREVIOUS layout state."
  (unless (equal previous id)
    (puthash previous (current-window-configuration)
             taskspaces--layouts))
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

(defun taskspaces-layout-forget (id)
  "Forget the saved window layout for ID."
  (remhash id taskspaces--layouts))

(defun taskspaces-layout-cleanup (present)
  "Forget layouts whose task IDs are absent from PRESENT."
  (maphash (lambda (id _layout)
             (when (and id (not (member id present)))
               (remhash id taskspaces--layouts)))
           taskspaces--layouts))

(defun taskspaces-layout-on-task-state-change (id previous)
  "Apply window layout isolation after task state changes."
  (taskspaces--activate-layout id previous))

(with-eval-after-load 'taskspaces
  (add-hook 'taskspaces-task-state-changed-hook
            #'taskspaces-layout-on-task-state-change)
  (add-hook 'taskspaces-cleanup-taskspace-hook
            #'taskspaces-layout-cleanup))

(provide 'taskspaces-layout)
;;; taskspaces-layout.el ends here
