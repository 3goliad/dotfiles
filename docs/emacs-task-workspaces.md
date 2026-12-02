# Emacs task workspaces

Use Emacs to switch among independent development tasks. Org tracks tasks, `taskspaces.el` provides isolated environments.

## Task records

A work task is an Org TODO item heading that:

- inherits or carries the `:work:` tag;
- has a non-empty `ID` property.

Task discovery covers Org agenda files. It is not limited to `tasks.org`.
A task does not need to be nested under a `Tasks` heading.

The capture file is `~/Work/org/tasks.org`:

```org
#+title: Work Tasks
#+filetags: :work:

* TODO Upgrade controller
:PROPERTIES:
:ID:       11111111-1111-1111-1111-111111111111
:ISSUE:    ABC-123
:END:
** Resources

** Notes

* TODO Prepare production plan
:PROPERTIES:
:ID:       22222222-2222-2222-2222-222222222222
:ISSUE:    ABC-123-PRODUCTION
:END:
** Resources

** Notes
```

Child tasks are ordinary nested Org headings with independent IDs and TODO
states. They do not require custom parent properties or a fixed parent heading.

## TODO states

Taskspaces does not define a fixed set of TODO states. Org's TODO keyword
configuration determines which headings are TODO items and which states are
done states.

There is no separate `ACTIVE` TODO state. State changes remain ordinary Org
operations. `taskspaces-block-task` uses `WAIT` and `taskspaces-finish-task`
uses `DONE` for the default task workflow.

## Active task

The running Org clock identifies the active task:

- clocking into a valid work heading clocks out the previous task;
- clocking out or canceling the clock closes the active taskspace;
- clocking into a personal or unrecognized heading leaves no active task.

Taskspaces synchronize live state from the running clock. Org clock persistence
may restore a matching work task at startup.

## Commands

- `taskspaces-show-task` opens the active heading or task switcher.
- `taskspaces-switch-task` switches taskspaces and clocks into a selected task.
- `taskspaces-close-task` clocks out and returns to shared buffers.
- `taskspaces-new-task` captures a top-level task in `tasks.org`.
- `taskspaces-new-child-task` captures a child under the heading at point or a
  selected task.
- `taskspaces-block-task` clocks out and marks a task `WAIT`.
- `taskspaces-unblock-task` clears `BLOCKER` and marks a task `TODO`.
- `taskspaces-finish-task` clocks out and marks a task `DONE`.
- `taskspaces-archive-task` archives a task in an Org done state.
- `taskspaces-switch-project` opens or creates the active task's worktree.
- `taskspaces-terminal` summons or dismisses the task terminal.
- `taskspaces-agenda` shows work-tagged task headings using Org's task matcher.

## Worktrees

Each task workspace uses its stable Org ID:

```text
~/Work/taskspaces/<stable-org-id>/
  bb/FLUX/base-governance
```

Worktree paths mirror paths below `~/Work`. Missing worktrees prompt for a
branch, defaulting to `<ISSUE>-<title-slug>` where `ISSUE` is present. New
branches start from the remote's default branch.

The worktree path and branch are appended once to the task heading's
`Resources` section. Switching tasks does not switch branches, merge changes,
deploy anything, or change cluster context.

## Layouts and buffers

A buffer belongs to a task when it is under that task's worktree directory or
was created as an application buffer while the task was active. Other buffers
and Org task records are shared.

Window configurations are preserved per stable task ID while Emacs remains
alive. Layouts do not need to survive an Emacs restart.

Task state and buffer ownership live in `taskspaces.el`.
`taskspaces-layout.el` owns saved window configurations,
`taskspaces-project.el` owns worktrees and project switching, and
`taskspaces-terminal.el` owns terminal isolation. Layout failures are isolated
from the active Org task state.

Extensions register through core-provided hooks and registries:

- `taskspaces-task-state-changed-hook`
- `taskspaces-cleanup-taskspace-hook`
- `taskspaces-known-taskspace-id-functions`
- `taskspaces-buffer-owner-functions`
- `taskspaces-buffer-tag-hook`

Extension failures are reported without changing `taskspaces-active`; later
extensions continue to run.

The personal package loads `taskspaces-layout.el`,
`taskspaces-project.el`, and `taskspaces-terminal.el` at the end of
`taskspaces.el`. Other modules can follow the same registration pattern for
additional isolation types.

## Archiving

`taskspaces-archive-task` requires an Org done state and calls Org's standard
`org-archive-subtree`. Org archiving uses the normal archive location:
`tasks.org_archive`.

Archiving clocks out the archived task and destroys its taskspace: owned buffers,
registered worktrees, layout state, and task directory.
