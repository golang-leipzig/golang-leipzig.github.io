# Records the Leipzig Gophers 2026 recap from the real season data
# (demo/data/2026: meetup titles and dates, RSVP/join/member stats, feedback).
# Run from the repository root:  make demo   (or: vhs demo/year-2026.tape)

Output demo/year-2026.gif

Require jq
Require glow

Set Shell "bash"
Set FontFamily "DejaVu Sans Mono"
Set FontSize 19
Set Width 1300
Set Height 820
Set Padding 20
Set Theme "Catppuccin Mocha"
Set TypingSpeed 60ms
Set WindowBar Colorful
Set WindowBarSize 36
Set BorderRadius 8
Set MarginFill "#1e1e2e"
Set Margin 24

# --- one-time setup, not recorded ---
Hide
Type "export REPO=$PWD PATH=$PWD/bin:$PATH PS1='❯ '"
Enter
Type "pkill -x mtyd 2>/dev/null; rm -rf /tmp/mty-demo; mkdir -p /tmp/mty-demo"
Enter
Type "cd /tmp/mty-demo && export XDG_CONFIG_HOME=/tmp/mty-demo/cfg MTY_API=http://127.0.0.1:8124"
Enter
Type "mty-seed2026 -data /tmp/mty-demo/data -src $REPO/demo/data/2026"
Enter
Type "mtyd --addr 127.0.0.1:8124 --data /tmp/mty-demo/data --out /tmp/mty-demo/out >/tmp/mty-demo/server.log 2>&1 &"
Enter
Sleep 1s
Type "clear"
Enter
Sleep 500ms
Show

# --- the season as the API sees it ---
Type "mty event list leipzig-gophers"
Enter
Sleep 5s

# --- what attendees said about #60 (all 5/5) ---
Type "clear"
Enter
Sleep 300ms
Type "ID=$(mty event list leipzig-gophers --json | jq -r '.items[3].id')"
Enter
Sleep 2s
Type "mty feedback list $ID"
Enter
Sleep 7s

# --- the page itself: date, venue, description, feedback ---
Type "clear"
Enter
Sleep 300ms
Type "glow -w 100 out/g/leipzig-gophers/nix-go-and-learning-with-llms/index.md"
Enter
Sleep 8s

# --- the year in numbers ---
Type "clear"
Enter
Sleep 500ms
Type "$REPO/demo/year.sh $REPO/demo/data/2026"
Enter
Sleep 9s

# --- what this is ---
Type "clear"
Enter
Sleep 300ms
Type "mty about"
Enter
Sleep 12s
