# What older plugins and apps see

From 1.0. When a release adds something that plugins and apps written before it never knew
(a new status, a new kind of content, content in more than one language), it decides what
they see of it, and writes the decision down here on its release day. Every later release
keeps it: it is part of what a plugin's or an app's API date promises
(`.agents/specs/forever-poc-lessons.md`). A rule that would change what an older plugin
already showed is not made: scope it to callers dated from this release, or to new
addresses.

Each entry is a `###` heading naming what was added, then the rule, as plainly as a site
owner would read it:

```
### Scheduled posts

Plugins dated before this release see a post only once it is live: lists, events and
counts leave out scheduled posts until their time.
```

New entries go under `## Unreleased`; a release renames it to its version and day, and its
notes carry the section as "For plugins and apps written before this release".

## Unreleased

## 0.12.0 (2026-12-29)

## 0.11.4 (2026-12-28)

## 0.11.3 (2026-12-22)

## 0.11.2 (2026-12-17)

## 0.11.1 (2026-12-15)

## 0.11.0 (2026-12-14)

## 0.10.1 (2026-12-11)

## 0.10.0 (2026-12-11)
