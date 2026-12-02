;;; taskspaces-project-tests.el --- ERT tests for taskspaces-project -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'taskspaces)

(ert-deftest taskspaces-project-test-slug ()
  "Task titles become usable branch-name slugs."
  (should (equal "upgrade-controller-api"
                 (taskspaces--slug "Upgrade Controller API")))
  (should (equal "" (taskspaces--slug "---"))))

(ert-deftest taskspaces-project-test-worktree-path-mirrors-checkout ()
  "Task worktree paths mirror checkout paths below the task ID."
  (let ((taskspaces-checkout-directory "/tmp/checkouts/")
        (taskspaces-taskspace-directory "/tmp/taskspaces/"))
    (should (equal "/tmp/taskspaces/test-id/team/repo/"
                   (taskspaces--worktree-path
                    "test-id" "/tmp/checkouts/team/repo")))))

(ert-deftest taskspaces-project-test-no-task-switch-project-uses-checkout ()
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

(provide 'taskspaces-project-tests)
;;; taskspaces-project-tests.el ends here
