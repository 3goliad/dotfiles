;;; taskspaces-terminal.el --- Task terminal isolation -*- lexical-binding: t; -*-

;;; Commentary:

;; Ghostel terminal isolation for taskspaces.

;;; Code:

(require 'project)

(defvar ghostel--process)

(declare-function ghostel-create "ghostel")
(declare-function taskspaces--buffer-owner "taskspaces")
(declare-function taskspaces--directory-owner "taskspaces")
(declare-function taskspaces--ensure-taskspace "taskspaces")

(defvar taskspaces-active)
 
(defcustom taskspaces-application-modes
  '(ghostel-mode eshell-mode shell-mode term-mode compilation-mode)
  "Modes whose non-file buffers belong to the task active when they start."
  :type '(repeat symbol)
  :group 'taskspaces)

(defvar-local taskspaces--terminal nil
  "Non-nil in terminals created by `taskspaces-terminal'.")
(put 'taskspaces--terminal 'permanent-local t)

(defun taskspaces-terminal-tag-buffer (buffer)
  "Tag an application BUFFER for the active task."
  (with-current-buffer buffer
    (when (and (not buffer-file-name)
               (derived-mode-p taskspaces-application-modes))
      (setq taskspaces--owner (or taskspaces-active :shared)))))

(with-eval-after-load 'taskspaces
  (add-hook 'taskspaces-buffer-tag-hook
            #'taskspaces-terminal-tag-buffer))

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

(provide 'taskspaces-terminal)
;;; taskspaces-terminal.el ends here
