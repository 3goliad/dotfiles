;;; taskspaces-project.el --- Project worktrees for taskspaces -*- lexical-binding: t; -*-

;;; Commentary:

;; Project isolation for taskspaces.
;;
;; Projects are represented by Git worktrees below a directory reserved for the
;; task with the stable Org ID.  Switching projects creates or selects the
;; worktree associated with the task that is global at that time.

;;; Code:

(require 'project)
(require 'seq)
(require 'subr-x)
(require 'org)

(defvar taskspaces-active)

(declare-function taskspaces--task-record-by-id "taskspaces")
(declare-function taskspaces--task-directory "taskspaces")
(declare-function taskspaces--taskspace-root "taskspaces")
(declare-function taskspaces--goto-task-id "taskspaces")

(defcustom taskspaces-checkout-directory (expand-file-name "~/Work/")
  "Directory whose layout task worktree paths mirror."
  :type 'directory
  :group 'taskspaces)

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

(defun taskspaces-project-cleanup (present)
  "Remove task directories whose IDs are absent from PRESENT."
  (let ((root (taskspaces--taskspace-root)))
    (when (file-directory-p root)
      (dolist (name (directory-files root nil "\\`[^.]"))
        (when (and (file-directory-p (expand-file-name name root))
                   (not (member name present)))
          (taskspaces--remove-task-worktrees name))))))

(with-eval-after-load 'taskspaces
  (add-hook 'taskspaces-cleanup-taskspace-hook
            #'taskspaces-project-cleanup))

(provide 'taskspaces-project)
;;; taskspaces-project.el ends here
