# A Bare Repository

With things I want in other repos so I don't have to keep recreating them.

This repository is licensed under any of the COPYING or LICENSE files present in it.

This repository will only ever contain a single commit.

## Using

Run commands something like the following to change this bare repository into a new repository for your new project.

```bash
; git clone git@git.sr.ht:~oconnor0/bare new
; cd new
; git remote remove origin
; mv COPYING-LGPL COPYING
; rm LICENSE-* COPYING-*
; mv bare.sublime-project new.sublime-project
; git add .
; git commit --amend --message 'feat: initial commit'
; git remote add origin git@git.sr.ht:~oconnor0/new
; git push --set-upstream origin master
```

