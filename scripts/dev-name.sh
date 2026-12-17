#!/bin/zsh
# The name a dev copy of Dew shows in the Dock and ⌘-Tab: "Dew <Feature> (Dev)", never plain "Dew", so it
# isn't taken for the installed app. <Feature> is, in words, the first of:
#   the words given, or DEW_DEV_FEATURE;
#   the checkout folder's name (worktree `workspace-row`: "Dew Workspace Row (Dev)"). A checkout copied
#   into one flat folder named after its whole path (home__dev__…__dew): only the last part counts;
#   for a worktree (folder t3-<id>-<id>, a random id), the checked-out branch, after its last /
#   (t3/welcome-member-card: "Dew Welcome Member Card (Dev)"); "Test" when it has none.
# Letters and digits only: the name goes into a path, and into the quoted commands that find the app's process
# (scripts/dev-app.sh).
#   scripts/dev-name.sh [WORDS]    prints the name
#   source scripts/dev-name.sh; dew_dev_name [WORDS]
dew_dev_name() {
  local feature="" word root="${${(%):-%x}:A:h:h}" words="${1:-${DEW_DEV_FEATURE:-}}"
  if [[ -z "$words" ]]; then
    words="${${root:t}##*__}"
    if [[ "$words" =~ '^t3-[0-9a-f]+-[0-9a-f]+$' ]]; then
      words="$(git -C "$root" symbolic-ref -q --short HEAD 2>/dev/null)"
      words="${words##*/}"
    fi
  fi
  words="${words//\'/}"
  for word in ${(s: :)${words//[^[:alnum:] ]/ }}; do feature+="${feature:+ }${(U)word[1]}${word[2,-1]}"; done
  print -r -- "Dew ${feature:-Test} (Dev)"
}
[[ $ZSH_EVAL_CONTEXT == toplevel ]] && dew_dev_name "$@"
true
