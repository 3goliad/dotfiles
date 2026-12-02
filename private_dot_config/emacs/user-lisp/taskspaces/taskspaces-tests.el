;;; taskspaces-tests.el --- ERT tests for taskspaces -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'taskspaces)

;;;; Happy-path public interface

(ert-deftest taskspaces-test-public-new-task ()
  "Capturing a new task produces a task that can be switched to."
  (let* ((directory (make-temp-file "taskspaces-capture-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file))
         (task-id "captured-task-id")
         visited
         clocked)
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"))
          (cl-letf (((symbol-function 'org-capture)
                     (lambda (arg template)
                       (should (equal '(nil "w") (list arg template)))
                       (with-current-buffer
                           (find-file-noselect taskspaces-task-file)
                         (goto-char (point-max))
                         (unless (bolp)
                           (insert "\n"))
                         (insert "* TODO Captured task :work:\n"
                                 ":PROPERTIES:\n"
                                 ":ID: " task-id "\n"
                                 ":END:\n"
                                 "** Resources\n\n** Notes\n")
                         (save-buffer)))))
            (taskspaces-new-task))
          (org-id-add-location task-id taskspaces-task-file)
          (should (seq-find
                   (lambda (record)
                     (equal task-id (plist-get record :id)))
                   (taskspaces--work-task-records)))
          (should (taskspaces--task-record-by-id task-id))
          (cl-letf (((symbol-function 'taskspaces--read-task-id)
                     (lambda (&rest _) task-id))
                    ((symbol-function 'taskspaces--goto-task-id)
                     (lambda (id)
                       (setq visited id)))
                    ((symbol-function 'org-clock-in)
                     (lambda (&rest _)
                       (setq clocked t)))
                    ((symbol-function 'taskspaces--clocked-task-record)
                     (lambda ()
                       (taskspaces--task-record-by-id task-id))))
            (taskspaces-switch-task)
            (should (equal task-id visited))
            (should clocked)))
      (delete-directory directory t))))


(ert-deftest taskspaces-test-public-show-active-task ()
  "Showing a current task visits its Org heading."
  (let* ((directory (make-temp-file "taskspaces-show-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file))
         (task-id "show-task-id"))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "* TODO Show task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: " task-id "\n"
                    ":END:\n"))
          (org-id-add-location task-id taskspaces-task-file)
          (let ((taskspaces-active task-id))
            (taskspaces-show-task)
            (should (equal task-id
                           (org-entry-get nil "ID")))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-public-show-no-active-task ()
  "Showing with no global task invokes the task switcher."
  (let ((taskspaces-active nil)
        switcher-called)
    (cl-letf (((symbol-function 'taskspaces-switch-task)
               (lambda ()
                 (setq switcher-called t))))
      (taskspaces-show-task)
      (should switcher-called))))

(ert-deftest taskspaces-test-public-show-invalid-active-task ()
  "Showing an invalid global task reports an error."
  (let ((taskspaces-active "missing-id"))
    (cl-letf (((symbol-function 'taskspaces--task-record-by-id)
               (lambda (_id) nil)))
      (should-error (taskspaces-show-task)
                    :type 'user-error))))

(ert-deftest taskspaces-test-public-switch-task ()
  "The switcher discovers a task and clocks into it."
  (let* ((directory (make-temp-file "taskspaces-switch-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file))
         (task-id "switch-task-id")
         (done-id "switch-done-id")
         clocked)
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "* TODO Switch task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: " task-id "\n"
                    ":END:\n"
                    "* DONE Already finished :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: " done-id "\n"
                    ":END:\n"))
          (org-id-add-location task-id taskspaces-task-file)
          (org-id-add-location done-id taskspaces-task-file)
          (should (seq-find
                   (lambda (record)
                     (equal task-id (plist-get record :id)))
                   (taskspaces--work-task-records)))
          (should (seq-find
                   (lambda (record)
                     (and (equal done-id (plist-get record :id))
                          (equal "DONE" (plist-get record :state))))
                   (taskspaces--work-task-records)))
          (let ((taskspaces-active nil))
            (cl-letf (((symbol-function 'taskspaces--read-task-id)
                       (lambda (&rest _) task-id))
                      ((symbol-function 'org-clock-in)
                       (lambda (&rest _)
                         (setq clocked t)))
                      ((symbol-function 'taskspaces--clocked-task-record)
                       (lambda ()
                         (taskspaces--task-record-by-id task-id))))
              (taskspaces-switch-task)
              (should clocked))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-public-switch-task-no-tasks ()
  "The switcher exits cleanly when no tasks exist."
  (let* ((directory (make-temp-file "taskspaces-no-switch-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+title: Work Tasks\n"))
          (should-not (taskspaces--work-task-records))
          (should-error (taskspaces-switch-task)
                        :type 'user-error))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-public-switch-away-from-task ()
  "Switching to another task clocks into the selected task."
  (let* ((directory (make-temp-file "taskspaces-switch-away-" t))
         (taskspaces-task-file (expand-file-name "tasks.org" directory))
         (org-agenda-files (list taskspaces-task-file))
         (old-id "old-task-id")
         (new-id "new-task-id")
         clocked-in)
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "* TODO Old task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: " old-id "\n"
                    ":END:\n"
                    "* TODO New task :work:\n"
                    ":PROPERTIES:\n"
                    ":ID: " new-id "\n"
                    ":END:\n"))
          (org-id-add-location old-id taskspaces-task-file)
          (org-id-add-location new-id taskspaces-task-file)
          (let ((taskspaces-active old-id))
            (cl-letf (((symbol-function 'taskspaces--read-task-id)
                       (lambda (&rest _) new-id))
                      ((symbol-function 'org-clock-in)
                       (lambda (&rest _)
                         (setq clocked-in t)))
                      ((symbol-function 'taskspaces--clocked-task-record)
                       (lambda ()
                         (taskspaces--task-record-by-id new-id))))
              (taskspaces-switch-task)
              (should clocked-in))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-public-deactivate ()
  "Deactivating the global task clocks it out."
  (let ((taskspaces-active "test-id")
        clocked-out)
    (cl-letf (((symbol-function 'org-clock-out)
               (lambda (&rest _)
                 (setq clocked-out t))))
      (taskspaces-deactivate)
      (should clocked-out))))

(ert-deftest taskspaces-test-public-deactivate-no-active-task ()
  "Deactivating with no global task reports an error."
  (let ((taskspaces-active nil)
        clocked-out)
    (cl-letf (((symbol-function 'org-clock-out)
               (lambda (&rest _)
                 (setq clocked-out t))))
      (should-error (taskspaces-deactivate)
                    :type 'user-error)
      (should-not clocked-out))))

(ert-deftest taskspaces-test-public-buffer-isolation ()
  "Buffers in the task directory are visible only to their task."
  (let ((taskspaces-taskspace-directory "/tmp/taskspaces/")
        (taskspaces-active "task-a"))
    (with-temp-buffer
      (setq default-directory "/tmp/taskspaces/task-a/repo/")
      (should (taskspaces--buffer-visible-p (current-buffer))))
    (with-temp-buffer
      (setq default-directory "/tmp/taskspaces/task-b/repo/")
      (should-not (taskspaces--buffer-visible-p (current-buffer))))
    (with-temp-buffer
      (setq default-directory "/tmp/Downloads/")
      (should (taskspaces--buffer-visible-p (current-buffer))))))

(ert-deftest taskspaces-test-public-agenda ()
  "The task agenda command invokes Org agenda."
  (let (agenda)
    (cl-letf (((symbol-function 'org-agenda)
               (lambda (arg command)
                 (setq agenda (list arg command)))))
      (taskspaces-agenda)
      (should (equal '(nil "W") agenda)))))

(ert-deftest taskspaces-test-public-taskify-todo-heading ()
  "Taskifying a TODO heading adds work tag and Org ID."
  (let* ((taskspaces-task-file (make-temp-file "taskspaces-taskify-" nil ".org"))
         (org-agenda-files (list taskspaces-task-file)))
    (unwind-protect
        (progn
          (with-temp-file taskspaces-task-file
            (insert "#+TODO: TODO(t) | DONE(d)\n"
                    "* TODO Taskify me\n"
                    ":PROPERTIES:\n"
                    ":END:\n"))
          (with-current-buffer (find-file-noselect taskspaces-task-file)
            (goto-char (point-min))
            (re-search-forward "Taskify me")
            (org-back-to-heading t)
            (let ((record (taskspaces-taskify-heading)))
              (should record)
              (should (member "work" (org-get-tags nil nil)))
              (should (not (string-empty-p
                            (org-entry-get nil "ID"))))
              (should (equal "Taskify me"
                             (plist-get record :title)))))
          (should (seq-find
                   (lambda (record)
                     (equal "Taskify me" (plist-get record :title)))
                   (taskspaces--work-task-records))))
      (delete-file taskspaces-task-file))))

(ert-deftest taskspaces-test-public-taskify-non-todo-heading ()
  "Taskifying a non-TODO heading reports an error."
  (with-temp-buffer
    (org-mode)
    (insert "* Plain heading\n")
    (goto-char (point-min))
    (should-error (taskspaces-taskify-heading)
                  :type 'user-error)))

;;;; Happy-path Org and Emacs hook surface

(ert-deftest taskspaces-test-org-clock-in-hook ()
  "Clock-in synchronization makes a valid task global."
  (let ((taskspaces-active nil)
        (taskspaces-task-state-changed-hook nil))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (run-hooks 'org-clock-in-hook)
      (should (equal "test-id" taskspaces-active)))))

(ert-deftest taskspaces-test-org-clock-in-non-task-deactivates ()
  "Clocking into a non-task TODO deactivates the global task."
  (let* ((directory (make-temp-file "taskspaces-personal-" t))
         (task-file (expand-file-name "tasks.org" directory))
         (personal-file (expand-file-name "personal.org" directory))
         (taskspaces-task-file task-file)
         (taskspaces-active "old-task-id")
         (org-agenda-files (list task-file)))
    (unwind-protect
        (progn
          (with-temp-file task-file
            (insert "#+filetags: :work:\n"
                    "* TODO Work task :work:\n"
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
              (cl-letf (((symbol-function 'org-clocking-p)
                         (lambda () t)))
                (run-hooks 'org-clock-in-hook)
                (should-not taskspaces-active)))))
      (delete-directory directory t))))

(ert-deftest taskspaces-test-org-clock-in-task-state-hook-contract ()
  "Clock-in reports the new and previous task IDs to extensions."
  (let ((taskspaces-active "old-id")
        (taskspaces-task-state-changed-hook nil)
        received)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (id previous)
                (setq received (list id previous))))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (taskspaces--sync-active-taskspace)
      (should (equal '("test-id" "old-id") received)))))

(ert-deftest taskspaces-test-org-clock-in-failing-hook ()
  "Clock-in still activates the task when an extension hook fails."
  (let ((taskspaces-active nil)
        (taskspaces-task-state-changed-hook nil)
        called)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'first called)))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (error "clock-in extension failed")))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'third called)))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (taskspaces--sync-active-taskspace)
      (should (equal "test-id" taskspaces-active))
      (should (equal '(first third) called)))))

(ert-deftest taskspaces-test-org-clock-out-hook ()
  "Clock-out synchronization clears the global task."
  (let ((taskspaces-active "test-id")
        (taskspaces-task-state-changed-hook nil))
    (cl-letf (((symbol-function 'save-some-buffers)
               (lambda (&rest _)))
              ((symbol-function 'taskspaces--clocked-task-record)
               (lambda () nil)))
      (run-hooks 'org-clock-out-hook)
      (should-not taskspaces-active))))

(ert-deftest taskspaces-test-org-clock-out-task-state-hook-contract ()
  "Clock-out reports nil and the previous task ID to extensions."
  (let ((taskspaces-active "test-id")
        (taskspaces-task-state-changed-hook nil)
        received)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (id previous)
                (setq received (list id previous))))
    (cl-letf (((symbol-function 'save-some-buffers)
               (lambda (&rest _)))
              ((symbol-function 'taskspaces--clocked-task-record)
               (lambda () nil)))
      (taskspaces--after-clock-out)
      (should (equal '(nil "test-id") received)))))

(ert-deftest taskspaces-test-org-clock-out-failing-hook ()
  "Clock-out still deactivates the task when an extension hook fails."
  (let ((taskspaces-active "test-id")
        (taskspaces-task-state-changed-hook nil)
        called)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'first called)))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (error "clock-out extension failed")))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'third called)))
    (cl-letf (((symbol-function 'save-some-buffers)
               (lambda (&rest _)))
              ((symbol-function 'taskspaces--clocked-task-record)
               (lambda () nil)))
      (taskspaces--after-clock-out)
      (should-not taskspaces-active)
      (should (equal '(first third) called)))))

(ert-deftest taskspaces-test-org-clock-cancel-hook ()
  "Clock cancellation clears the global task."
  (let ((taskspaces-active "test-id")
        (taskspaces-task-state-changed-hook nil))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda () nil)))
      (run-hooks 'org-clock-cancel-hook)
      (should-not taskspaces-active))))

(ert-deftest taskspaces-test-org-clock-cancel-task-state-hook-contract ()
  "Clock cancellation reports nil and the previous task ID to extensions."
  (let ((taskspaces-active "test-id")
        (taskspaces-task-state-changed-hook nil)
        received)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (id previous)
                (setq received (list id previous))))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda () nil)))
      (taskspaces--sync-active-taskspace)
      (should (equal '(nil "test-id") received)))))

(ert-deftest taskspaces-test-org-clock-cancel-failing-hook ()
  "Clock cancellation still deactivates the task when an extension hook fails."
  (let ((taskspaces-active "test-id")
        (taskspaces-task-state-changed-hook nil)
        called)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'first called)))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (error "clock-cancel extension failed")))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'third called)))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda () nil)))
      (taskspaces--sync-active-taskspace)
      (should-not taskspaces-active)
      (should (equal '(first third) called)))))

(ert-deftest taskspaces-test-emacs-startup-hook ()
  "Emacs startup synchronization restores a valid clocked task."
  (let ((taskspaces-active nil)
        (taskspaces-task-state-changed-hook nil))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (run-hooks 'emacs-startup-hook)
      (should (equal "test-id" taskspaces-active)))))

(ert-deftest taskspaces-test-emacs-startup-task-state-hook-contract ()
  "Startup synchronization reports the restored task and no previous task."
  (let ((taskspaces-active nil)
        (taskspaces-task-state-changed-hook nil)
        received)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (id previous)
                (setq received (list id previous))))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (taskspaces--sync-active-taskspace)
      (should (equal '("test-id" nil) received)))))

(ert-deftest taskspaces-test-emacs-startup-failing-hook ()
  "Startup still restores the task when an extension hook fails."
  (let ((taskspaces-active nil)
        (taskspaces-task-state-changed-hook nil)
        called)
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'first called)))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (error "startup extension failed")))
    (add-hook 'taskspaces-task-state-changed-hook
              (lambda (&rest _)
                (push 'third called)))
    (cl-letf (((symbol-function 'taskspaces--clocked-task-record)
               (lambda ()
                 (list :id "test-id"
                       :title "Test task"
                       :state "TODO"))))
      (taskspaces--sync-active-taskspace)
      (should (equal "test-id" taskspaces-active))
      (should (equal '(first third) called)))))

(ert-deftest taskspaces-test-org-archive-hook ()
  "Archiving a clocked task clocks out and schedules cleanup."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Test task :work:\n"
            ":PROPERTIES:\n"
            ":ID: test-id\n"
            ":END:\n")
    (goto-char (point-min))
    (let ((taskspaces-active "test-id")
          clocked-out
          cleanup-scheduled)
      (cl-letf (((symbol-function 'org-clocking-p)
                 (lambda () t))
                ((symbol-function 'taskspaces--clocked-task-record)
                 (lambda ()
                   (list :id "test-id"
                         :title "Test task"
                         :state "TODO")))
                ((symbol-function 'org-clock-out)
                 (lambda (&rest _)
                   (setq clocked-out t)))
                ((symbol-function 'run-at-time)
                 (lambda (&rest _)
                   (setq cleanup-scheduled t))))
        (taskspaces--org-archive-hook)
        (should clocked-out)
        (should cleanup-scheduled)))))

(ert-deftest taskspaces-test-org-archive-cleanup-hook-contract ()
  "Archiving schedules cleanup with the current present task IDs."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Test task :work:\n"
            ":PROPERTIES:\n"
            ":ID: test-id\n"
            ":END:\n")
    (goto-char (point-min))
    (let ((taskspaces-active "test-id")
          (taskspaces-cleanup-taskspace-hook nil)
          scheduled-present)
      (add-hook 'taskspaces-cleanup-taskspace-hook
                (lambda (present)
                  (setq scheduled-present present)))
      (cl-letf (((symbol-function 'org-clocking-p)
                 (lambda () nil))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat function &rest args)
                   (apply function args))))
        (taskspaces--org-archive-hook)
        (should (listp scheduled-present))))))

(ert-deftest taskspaces-test-org-archive-failing-cleanup-hook ()
  "Archiving still schedules cleanup when an extension hook fails."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO Test task :work:\n"
            ":PROPERTIES:\n"
            ":ID: test-id\n"
            ":END:\n")
    (goto-char (point-min))
    (let ((taskspaces-active "test-id")
          (taskspaces-cleanup-taskspace-hook nil)
          cleanup-scheduled
          called)
      (add-hook 'taskspaces-cleanup-taskspace-hook
                (lambda (&rest _)
                  (push 'first called)))
      (add-hook 'taskspaces-cleanup-taskspace-hook
                (lambda (&rest _)
                  (error "archive cleanup extension failed")))
      (add-hook 'taskspaces-cleanup-taskspace-hook
                (lambda (&rest _)
                  (push 'third called)))
      (cl-letf (((symbol-function 'org-clocking-p)
                 (lambda () nil))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat function &rest args)
                   (setq cleanup-scheduled t)
                   (apply function args))))
        (taskspaces--org-archive-hook)
        (should cleanup-scheduled)
        (should (equal '(first third) called))))))

(require 'taskspaces-layout-tests)
(require 'taskspaces-project-tests)

(provide 'taskspaces-tests)
;;; taskspaces-tests.el ends here
