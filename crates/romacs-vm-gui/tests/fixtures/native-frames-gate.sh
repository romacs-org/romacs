# native-frames.el's gated child: marks child-started, waits at most about
# 30 seconds for the file DIR/gate, then marks child-done and prints ok.
#
# One SIGINT, as a C-g's stop of call-process sends, must end it.  Without
# the trap, bash runs on when a SIGINT reaches it but not the `sleep' it
# waits for (the signal lands between fork and exec), because a foreground
# child that exits normally reads as one that handled the signal.
trap 'exit 130' INT
d=$1
mark() { printf '%s\n' "$2" > "$d/$1.part" && mv "$d/$1.part" "$d/$1"; }
mark child-started "pid=$$"
i=0
while [ ! -e "$d/gate" ] && [ $i -lt 1500 ]; do sleep 0.02; i=$((i+1)); done
[ -e "$d/gate" ] || exit 7
mark child-done gate=open
printf ok
