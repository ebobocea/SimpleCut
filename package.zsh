#!/bin/zsh
# Developer step: packs Sources/ and icon.png into the single file build-simplecut.zsh.
setopt err_exit
cd "${0:A:h}"
{
  cat build-head.zsh
  for file in Sources/*.swift; do
    print -r -- "cat > \"\$WORK/src/${file:t}\" <<'SIMPLECUT_END'"
    cat "$file"
    print -r -- "SIMPLECUT_END"
  done
  print -r -- "base64 -D > \"\$WORK/icon.png\" <<'SIMPLECUT_END'"
  base64 -b 120 -i icon.png
  print -r -- "SIMPLECUT_END"
  cat build-tail.zsh
} > build-simplecut.zsh
