#!/bin/bash
# Runs the offline suite inside Hammerspoon. Results go through a file, so a
# stuck or stale `hs` client cannot hang the run or fake a failure.
cd "$(dirname "$0")" || exit 1
out=$(mktemp); trap 'rm -f "$out"' EXIT
hs -c "local lines={}; local env=setmetatable({print=function(...) local t=table.pack(...) for i=1,t.n do t[i]=tostring(t[i]) end lines[#lines+1]=table.concat(t,' ') end},{__index=_G}); local fn,err=loadfile([[$PWD/test-vibekey.lua]],'t',env); local ok=false; if fn then ok,err=xpcall(fn,debug.traceback) end; if not ok then lines[#lines+1]='FAILED: '..tostring(err) end; local f=io.open([[$out]],'w'); f:write(table.concat(lines,'\n'),'\nDONE\n'); f:close()" </dev/null >/dev/null 2>&1 &
for _ in $(seq 1 100); do grep -q '^DONE$' "$out" && break; sleep 0.1; done
grep -q '^DONE$' "$out" || { echo "FAILED: no result in 10s"; exit 1; }
grep -v '^DONE$' "$out"; ! grep -q '^FAILED' "$out"
