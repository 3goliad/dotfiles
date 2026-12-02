;;; taskspaces-tests.el --- ERT tests for taskspaces -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'taskspaces)
(require 'taskspaces-layout)
(require 'taskspaces-project)
(require 'taskspaces-terminal)

(ert-deftest taskspaces-test-public-functions-use-prefix ()
  "Public taskspaces functions use the taskspaces- prefix."
  (mapatoms
   (lambda (symbol)
     (when (and (fboundp symbol)
                (let ((name (symbol-name symbol)))
                  (and (or (string-prefix-p "taskspace-" name)
                           (string-prefix-p "work-task-" name))
                       (not (string-prefix-p "taskspaces-" name)))))
       (ert-fail (format "Old public function name: %s" symbol))))))

(ert-deftest taskspaces-test-directory-owner ()
  "Stable task IDs own directories below the taskspace root."
  (let ((taskspaces-taskspace-directory "/tmp/taskspaces/")
        (taskspaces-active "test-id"))
    (should (equal "test-id"
                   (taskspaces--directory-owner
                    "/tmp/taskspaces/test-id/repo")))
    (should-not (taskspaces--directory-owner
                 "/tmp/taskspaces-other/test-id/repo"))
    (with-temp-buffer
      (setq default-directory "/tmp/taskspaces/test-id/repo/")
      (should (equal "test-id"
                     (taskspaces--buffer-owner (current-buffer)))))))

(ert-deftest taskspaces-test-slug ()
  "Task titles become usable branch-name slugs."
  (should (equal "upgrade-controller-api"
                 (taskspaces--slug "Upgrade Controller API")))
  (should (equal "" (taskspaces--slug "---"))))

(ert-deftest taskspaces-test-task-record-at-point-requires-org-mode ()
  "Task metadata is parsed only in an Org heading."
  (let ((org-todo-keywords
         '((sequence "TODO(t)" "WAIT(w!)" "|" "DONE(d!)"))))
    (with-temp-buffer
      (insert "* TODO Work task\n"
              ":PROPERTIES:\n"
              ":ID: test-id\n"
              ":END:\n")
      (goto-char (point-min))
      (should-not (taskspaces--task-record-at-point)))
    (with-temp-buffer
      (org-mode)
      (insert "* TODO Work task :work:\n"
              ":PROPERTIES:\n"
              ":ID: test-id\n"
              ":END:\n")
      (goto-char (point-min))
      (let ((record (taskspaces--task-record-at-point)))
        (should record)
        (should (equal "test-id" (plist-get record :id)))))))

(ert-deftest taskspaces-test-worktree-path-mirrors-checkout ()
  "Task worktree paths mirror checkout paths below the task ID."
  (let ((taskspaces-checkout-directory "/tmp/checkouts/")
        (taskspaces-taskspace-directory "/tmp/taskspaces/"))
    (should (equal "/tmp/taskspaces/test-id/team/repo/"
                   (taskspaces--worktree-path
                    "test-id" "/tmp/checkouts/team/repo")))))

(ert-deftest taskspaces-test-no-task-switch-project-uses-checkout ()
  "Switching projects with no active task forwards the regular checkout."
  (let ((taskspaces-active nil)
        (taskspaces-taskspace-directory "/tmp/taskspaces/")
        switched-to)
    (cl-letf (((symbol-function 'project-known-project-roots)
               (lambda () '("~/Work/team/repo")))
              ((symbol-function 'project-switch-project)
               (lambda (directory)
                 (setq switched-to directory))))
      (taskspaces-switch-project "~/Work/team/repo")
      (should (equal (expand-file-name "~/Work/team/repo/")
                     switched-to)))))

(ert-deftest taskspaces-test-switch-task-with-no-active-task-skips-leave ()
  "Switching from no active task does not clock out or leave."
  (let ((taskspaces-active nil)
        leave-called
        clocked-id)
    (cl-letf (((symbol-function 'taskspaces--read-task-id)
               (lambda (&rest _) "test-id"))
              ((symbol-function 'taskspaces--task-record-by-id)
               (lambda (_id)
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO")))
              ((symbol-function 'taskspaces--leave)
               (lambda (&rest _)
                 (setq leave-called t)))
              ((symbol-function 'taskspaces--goto-task-id)
               (lambda (_id) nil))
              ((symbol-function 'org-clock-in)
               (lambda (&rest _)
                 (setq clocked-id "test-id")))
              ((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (taskspaces-switch-task)
      (should-not leave-called)
      (should (equal "test-id" clocked-id)))))

(ert-deftest taskspaces-test-switch-task-to-active-task-is-no-op ()
  "Selecting the active task logs a message and leaves state unchanged."
  (let ((taskspaces-active "test-id")
        leave-called
        goto-called
        clock-in-called
        message-text)
    (cl-letf (((symbol-function 'taskspaces--read-task-id)
               (lambda (&rest _) "test-id"))
              ((symbol-function 'taskspaces--task-record-by-id)
               (lambda (_id)
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO")))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq message-text
                       (apply #'format format-string args))))
              ((symbol-function 'taskspaces--leave)
               (lambda (&rest _)
                 (setq leave-called t)))
              ((symbol-function 'taskspaces--goto-task-id)
               (lambda (_id)
                 (setq goto-called t)))
              ((symbol-function 'org-clock-in)
               (lambda (&rest _)
                 (setq clock-in-called t))))
      (taskspaces-switch-task)
      (should-not leave-called)
      (should-not goto-called)
      (should-not clock-in-called)
      (should (string-match-p "already active" message-text))
      (should (equal "test-id" taskspaces-active)))))

(ert-deftest taskspaces-test-show-task-rejects-invalid-active-task ()
  "Showing an active task with no Org record throws an unknown-task error."
  (let ((taskspaces-active "missing-id"))
    (cl-letf (((symbol-function 'taskspaces--task-record-by-id)
               (lambda (_id) nil)))
      (should-error (taskspaces-show-task) :type 'user-error))))

(ert-deftest taskspaces-test-hide-foreign-windows-skips-deleted-windows ()
  "Foreign-window cleanup ignores windows deleted during layout changes."
  (let* ((live-window (selected-window))
         (deleted-window (split-window-right)))
    (unwind-protect
        (progn
          (delete-window deleted-window)
          (cl-letf (((symbol-function 'window-list)
                     (lambda (&rest _) (list live-window deleted-window))))
            (taskspaces--hide-foreign-windows)
            (should (window-live-p live-window))))
      (ignore-errors (delete-window deleted-window))
      (ignore-errors (delete-other-windows)))))

(ert-deftest taskspaces-test-restore-layout-falls-back-after-invalid-window ()
  "Invalid saved layouts are discarded and rebuilt as fresh layouts."
  (let ((taskspaces-active nil)
        (taskspaces--layouts (make-hash-table :test #'equal))
        fresh-called)
    (puthash "test-id" 'stale-layout taskspaces--layouts)
    (cl-letf (((symbol-function 'window-configuration-frame)
               (lambda (_layout) (selected-frame)))
              ((symbol-function 'set-window-configuration)
               (lambda (_layout)
                 (signal 'wrong-type-argument
                         '(window-live-p nil))))
              ((symbol-function 'taskspaces--fresh-layout)
               (lambda (_id) (setq fresh-called t)))
              ((symbol-function 'taskspaces--hide-foreign-windows)
               (lambda () nil)))
      (taskspaces--activate "test-id")
      (should fresh-called)
      (should-not (gethash "test-id" taskspaces--layouts)))))

(ert-deftest taskspaces-test-layout-error-preserves-active-task ()
  "A layout isolation failure does not change the active Org task state."
  (let ((taskspaces-active nil))
    (cl-letf (((symbol-function 'taskspaces--activate-layout)
               (lambda (&rest _)
                 (error "layout switch failed"))))
      (taskspaces--activate "test-id")
      (should (equal "test-id" taskspaces-active)))))

(ert-deftest taskspaces-test-state-extension-hook ()
  "Task state changes dispatch new and previous IDs to extensions."
  (let ((taskspaces-active nil)
        (taskspaces-task-state-changed-hook nil)
        observed)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (id previous)
                (setq observed (list id previous))))
    (taskspaces--activate "test-id")
    (should (equal '("test-id" nil) observed))))

(ert-deftest taskspaces-test-extension-discovery-and-cleanup ()
  "Extensions contribute IDs and receive centralized cleanup."
  (let ((taskspaces-known-taskspace-id-functions nil)
        (taskspaces-cleanup-taskspace-hook nil)
        cleaned)
    (setq taskspaces-known-taskspace-id-functions
          (list (lambda () '("extension-id"))))
    (add-hook 'taskspaces-cleanup-taskspace-hook
              (lambda (id)
                (setq cleaned id)))
    (should (member "extension-id"
                    (taskspaces--known-taskspace-ids)))
    (taskspaces--run-extension-hook
     'taskspaces-cleanup-taskspace-hook "extension-id")
    (should (equal "extension-id" cleaned))))

(ert-deftest taskspaces-test-extension-buffer-owner ()
  "Buffer ownership dispatch stops at the first extension owner."
  (let ((taskspaces-buffer-owner-functions
         (list (lambda (_buffer) "extension-id")
               (lambda (_buffer) "later-id"))))
    (should (equal "extension-id"
                   (taskspaces--extension-buffer-owner
                    (current-buffer))))))

(ert-deftest taskspaces-test-extension-hook-errors-continue ()
  "One failing extension hook does not stop later extensions."
  (let ((taskspaces-task-state-changed-hook nil)
        called)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _) (error "first extension failed")))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _) (setq called t)))
    (taskspaces--run-extension-hook
     'taskspaces-task-state-changed-hook "test-id" nil)
    (should called)))

(ert-deftest taskspaces-test-task-records-from-agenda-files ()
  "Work-tagged ID TODOs are discovered from Org agenda files."
  (let* ((directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"
                    "* TODO Upgrade Controller API\n"
                    ":PROPERTIES:\n"
                    ":ID: test-id\n"
                    ":ISSUE: ABC-123\n"
                    ":END:\n"))
          (let ((records (taskspaces--active-task-records)))
            (should (= 1 (length records)))
            (should (equal "test-id"
                           (plist-get (car records) :id)))
            (should (equal "ABC-123"
                           (plist-get (car records) :issue)))
            (should (equal "TODO"
                           (plist-get (car records) :state)))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-task-records-from-any-agenda-file ()
  "Task discovery includes valid work headings outside the capture file."
  (let* ((directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (work-file (expand-file-name "other.org" directory))
         (org-agenda-files (list taskspaces-task-file work-file)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"))
          (with-temp-file work-file
            (insert "#+title: Another work file\n"
                    "#+filetags: :work:\n"
                    "* TODO Work from another file\n"
                    ":PROPERTIES:\n"
                    ":ID: other-file-id\n"
                    ":ISSUE: OTHER-1\n"
                    ":END:\n"))
          (let ((records (taskspaces--active-task-records)))
            (should (= 1 (length records)))
            (should (equal "other-file-id"
                           (plist-get (car records) :id)))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-switcher-includes-work-headings-in-any-todo-state ()
  "Switcher discovery includes work TODO headings with IDs, regardless of state."
  (let* ((org-todo-keywords
          '((sequence "TODO(t)" "WAIT(w!)" "NEXT(n)" "|" "DONE(d!)")))
         (directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "* TODO Ready task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: ready-id\n"
                    ":END:\n"
                    "* WAIT Blocked task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: blocked-id\n"
                    ":BLOCKER: Waiting for review\n"
                    ":END:\n"
                    "* NEXT Next task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: next-id\n"
                    ":END:\n"
                    "* DONE Finished task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: done-id\n"
                    ":END:\n"
                    "* Personal\n"
                    "** TODO Personal task\n"
                    ":PROPERTIES:\n"
                    ":ID: personal-id\n"
                    ":END:\n"))
          (let ((ids (mapcar (lambda (record) (plist-get record :id))
                             (taskspaces--active-task-records))))
            (should (member "ready-id" ids))
            (should (member "blocked-id" ids))
            (should (member "next-id" ids))
            (should (member "done-id" ids))
            (should-not (member "personal-id" ids))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-task-record-by-id ()
  "Stable IDs resolve in any Org file."
  (let* ((directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (work-file (expand-file-name "work.org" directory))
         (org-agenda-files (list (expand-file-name "agenda.org" directory))))
    (unwind-protect
        (progn
          (with-temp-file work-file
            (insert "#+title: Work\n"
                    "#+filetags: :work:\n"
                    "* TODO Upgrade Controller API\n"
                    ":PROPERTIES:\n"
                    ":ID: test-id\n"
                    ":ISSUE: ABC-123\n"
                    ":END:\n"))
          (org-id-add-location "test-id" work-file)
          (let ((record (taskspaces--task-record-by-id "test-id")))
            (should record)
            (should (equal "ABC-123" (plist-get record :issue)))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-goto-done-task ()
  "Archiving can locate a DONE task by stable ID."
  (let* ((org-todo-keywords
          '((sequence "TODO(t)" "WAIT(w!)" "|" "DONE(d!)")))
         (directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"
                    "* DONE Finished task\n"
                    ":PROPERTIES:\n"
                    ":ID: done-id\n"
                    ":END:\n"))
          (org-id-add-location "done-id" taskspaces-task-file)
          (taskspaces--goto-task-id "done-id")
          (should (equal "Finished task"
                         (org-get-heading t t t t))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-clocked-task-record-requires-valid-work-task ()
  "The running clock activates only recognized work TODO headings."
  (let* ((directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"
                    "* TODO Work task\n"
                    ":PROPERTIES:\n"
                    ":ID: test-id\n"
                    ":END:\n"))
          (with-current-buffer (find-file-noselect taskspaces-task-file)
            (goto-char (point-min))
            (re-search-forward "test-id")
            (org-back-to-heading t)
            (let* ((position (point-marker))
                   (org-clock-hd-marker position)
                   (org-clock-marker position))
              (should (equal "test-id"
                             (plist-get
                              (taskspaces--clocked-task-record)
                              :id))))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-clocked-done-task-is-active ()
  "A running clock on a DONE task remains an active task."
  (let* ((org-todo-keywords
          '((sequence "TODO(t)" "WAIT(w!)" "|" "DONE(d!)")))
         (directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"
                    "* DONE Finished task\n"
                    ":PROPERTIES:\n"
                    ":ID: done-id\n"
                    ":END:\n"))
          (with-current-buffer (find-file-noselect taskspaces-task-file)
            (goto-char (point-min))
            (re-search-forward "done-id")
            (org-back-to-heading t)
            (let* ((position (point-marker))
                   (org-clock-hd-marker position)
                   (org-clock-marker position))
              (should (equal "done-id"
                             (plist-get
                              (taskspaces--clocked-task-record)
                              :id))))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-clocked-personal-task-is-not-active ()
  "A running clock outside Org agenda files has no taskspace."
  (let* ((task-file (make-temp-file "taskspaces-task-" nil ".org"))
         (personal-file (make-temp-file "taskspaces-personal-" nil ".org"))
         (taskspaces-task-file task-file))
    (unwind-protect
        (progn
          (with-temp-file task-file
            (insert "#+filetags: :work:\n"
                    "* TODO Work task\n"
                    ":PROPERTIES:\n"
                    ":ID: test-id\n"
                    ":END:\n"))
          (with-temp-file personal-file
            (insert "* TODO Personal task\n"))
          (with-current-buffer (find-file-noselect personal-file)
            (goto-char (point-min))
            (let* ((position (point-marker))
                   (org-clock-hd-marker position)
                   (org-clock-marker position))
              (should-not (taskspaces--clocked-task-record)))))
      (delete-file task-file)
      (delete-file personal-file))))

(ert-deftest taskspaces-test-candidate-label ()
  "Switcher labels include issue, hierarchy, state, and blocker."
  (let ((record (list :id "test-id"
                      :issue "ABC-123"
                      :title "Upgrade API"
                      :state "WAIT"
                      :blocker "Waiting for review"
                      :outline-path '("Tasks" "Upgrade API"))))
    (should (string-match-p "ABC-123"
                            (taskspaces--candidate-label record)))
    (should (string-match-p "\\[WAIT\\]"
                            (taskspaces--candidate-label record)))
    (should (string-match-p "Waiting for review"
                            (taskspaces--candidate-label record)))))

(ert-deftest taskspaces-test-cleanup-destroys-taskspace-for-absent-id ()
  "Cleanup tears down a live taskspace when its ID leaves Org agenda files."
  (let* ((directory (make-temp-file "taskspaces-root-" t))
         (task-file (make-temp-file "taskspaces-" nil ".org"))
         (taskspaces-taskspace-directory (file-name-as-directory directory))
         (taskspaces-task-file task-file)
         (org-agenda-files (list task-file))
         (taskspaces-active nil)
         (taskspaces--layouts (make-hash-table :test #'equal))
         (task-dir (expand-file-name "missing-id" directory)))
    (unwind-protect
        (progn
          (make-directory task-dir t)
          (with-temp-file task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"))
          (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
                     (lambda () nil)))
            (taskspaces--cleanup-taskspaces)
            (should-not (file-directory-p task-dir))))
      (delete-directory directory t)
      (delete-file task-file))))

(ert-deftest taskspaces-test-capture-templates-use-stable-id ()
  "Capture templates create work TODOs with generated Org IDs."
  (let ((templates (with-eval-after-load 'org-capture
                     org-capture-templates)))
    (should (seq-find
             (lambda (template)
               (and (equal "w" (car template))
                    (equal '(file taskspaces-task-file) (nth 3 template))
                    (string-match-p ":ID: %(org-id-new)"
                                    (nth 4 template))
                    (string-match-p "\\*\\* Resources"
                                    (nth 4 template))))
             templates))
    (should (seq-find
             (lambda (template)
               (and (equal "c" (car template))
                    (equal '(file+function taskspaces-task-file
                                           taskspaces--goto-capture-parent)
                           (nth 3 template))
                    (string-match-p ":ID: %(org-id-new)"
                                    (nth 4 template))))
             templates))))

(ert-deftest taskspaces-test-no-capture-finalizer ()
  "Capture templates use standard Org capture finalization."
  (should-not (fboundp 'taskspaces--prepare-capture-finalize))
  (should-not (fboundp 'taskspaces--required-task-value)))

(ert-deftest taskspaces-test-no-task-file-wrapper ()
  "Capture templates use taskspaces-task-file directly."
  (should-not (fboundp 'taskspaces--task-file)))

(ert-deftest taskspaces-test-child-capture-target ()
  "Child capture positions at the selected parent heading."
  (let* ((directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"
                    "* TODO Parent task\n"
                    ":PROPERTIES:\n"
                    ":ID: parent-id\n"
                    ":END:\n"))
          (org-id-add-location "parent-id" taskspaces-task-file)
          (cl-letf (((symbol-function 'org-capture-get)
                     (lambda (property &optional _)
                       (if (eq property :taskspaces-parent-id)
                           "parent-id"
                         nil))))
            (with-current-buffer (find-file-noselect taskspaces-task-file)
              (taskspaces--goto-capture-parent)
              (should (org-at-heading-p))
              (should (equal "Parent task"
                             (org-get-heading t t t t))))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-child-capture-target-in-another-org-file ()
  "Child capture switches to the parent heading's Org file."
  (let* ((directory (make-temp-file "taskspaces-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (work-file (expand-file-name "work.org" directory))
         (org-agenda-files (list taskspaces-task-file work-file)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"
                    "#+filetags: :work:\n"))
          (with-temp-file work-file
            (insert "#+title: Work\n"
                    "#+filetags: :work:\n"
                    "* TODO Parent task\n"
                    ":PROPERTIES:\n"
                    ":ID: parent-id\n"
                    ":END:\n"))
          (org-id-add-location "parent-id" work-file)
          (cl-letf (((symbol-function 'org-capture-get)
                     (lambda (property &optional _)
                       (if (eq property :taskspaces-parent-id)
                           "parent-id"
                         nil))))
            (with-current-buffer (find-file-noselect taskspaces-task-file)
              (taskspaces--goto-capture-parent)
              (should (file-equal-p work-file buffer-file-name))
              (should (equal "Parent task"
                             (org-get-heading t t t t))))))
      (delete-directory directory t))))

(provide 'taskspaces-tests)
;;; taskspaces-tests.el ends here
