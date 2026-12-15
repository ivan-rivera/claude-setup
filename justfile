# Claude Code harness setup — modelled on omp-setup
#
# Symlinks harness/ into ~/.claude (config dirs only — runtime state like
# sessions/, projects/, and plugins/ stays in ~/.claude untouched).

claude_dir  := env("HOME") / ".claude"
bin_dir     := env("HOME") / ".local" / "bin"
backup_dir  := env("HOME") / ".claude-backup"
harness_dir := justfile_directory() / "harness"
date_suffix := `date +%Y-%m-%d`

harness_dirs := "rules agents skills commands hooks"
launchers    := "claude-or claude-glm claude-gemini claude-deepseek"
ocr_model    := env_var_or_default("OCR_MODEL", "z-ai/glm-5.3")

# Show all available targets
help:
    @just --list --unsorted

# Back up ~/.claude and ~/.claude.json into ~/.claude-backup (skips if one exists)
backup:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -e "{{ backup_dir }}" ]; then
        echo "Backup already exists at {{ backup_dir }} — skipping."
        echo "Delete it first if you want a fresh backup."
        exit 0
    fi
    echo "Backing up ~/.claude -> {{ backup_dir }} ..."
    ditto "$HOME/.claude" "{{ backup_dir }}"
    cp "$HOME/.claude.json" "{{ backup_dir }}/claude.json"
    [ -f "$HOME/.zshrc" ] && cp "$HOME/.zshrc" "{{ backup_dir }}/zshrc"
    echo "Done ({{ backup_dir }})."

# Install/update the Open Code Review (ocr) CLI and pin its OpenRouter config.
# Global npm install, shared across any harness on this machine.
install-ocr:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "Installing/updating Open Code Review (ocr)..."
    npm install -g @alibaba-group/open-code-review@latest
    echo "  Installed: $(ocr --version 2>/dev/null | head -1 || true)"
    ocr config set provider openrouter
    ocr config set model "{{ ocr_model }}"
    if [ -n "${OPENROUTER_API_KEY:-}" ]; then
        ocr llm test
    else
        echo "  Warning: OPENROUTER_API_KEY not set — skipped 'ocr llm test' (key is read from the environment at review time)."
    fi

# Install/update the AgentsView session archive (https://agentsview.io)
install-agentsview:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "Installing/updating AgentsView..."
    curl -fsSL https://agentsview.io/install.sh | bash
    # The installer prefers /usr/local/bin and falls back to ~/.local/bin.
    bin=$(command -v agentsview || true)
    [ -n "$bin" ] || bin=$([ -x "$HOME/.local/bin/agentsview" ] && echo "$HOME/.local/bin/agentsview" || true)
    [ -n "$bin" ] || { echo "Installer did not produce an agentsview binary — aborting." >&2; exit 1; }
    echo "  Installed: $("$bin" --version 2>/dev/null | head -1 || echo unknown) at $bin"
    echo "  Indexing discovered sessions (auto-starts the archive daemon; first run can take a while)..."
    "$bin" sync
    echo "  Web UI: agentsview serve  →  http://127.0.0.1:8080"

# Open Docker Desktop at login so the Hindsight container returns after a reboot
hindsight-autostart:
    #!/usr/bin/env bash
    set -euo pipefail
    label=com.hindsight.docker
    plist="$HOME/Library/LaunchAgents/$label.plist"
    domain="gui/$(id -u)"
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" <<EOF
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>$label</string>
        <key>ProgramArguments</key>
        <array>
            <string>/bin/sh</string>
            <string>-c</string>
            <string>pgrep -xq "Docker Desktop" || exec /usr/bin/open -g -j -a Docker</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>LimitLoadToSessionType</key>
        <string>Aqua</string>
        <key>StandardErrorPath</key>
        <string>$HOME/.hindsight/docker-autostart.log</string>
    </dict>
    </plist>
    EOF
    plutil -lint -s "$tmp"
    mkdir -p "$(dirname "$plist")" "$HOME/.hindsight"
    if ! cmp -s "$tmp" "$plist"; then
        launchctl bootout "$domain/$label" 2>/dev/null || true
        install -m 644 "$tmp" "$plist"
    fi
    launchctl print "$domain/$label" >/dev/null 2>&1 || launchctl bootstrap "$domain" "$plist"
    echo "Docker Desktop opens at login ($label)."

# Hindsight's data persists in the hindsight-data Docker volume, and Docker restarts
# the container. LLM = z-ai/glm-5.3-flash via OpenRouter (needs OPENROUTER_API_KEY).
# LLM_TIMEOUT=600 covers slow calls, MAX_CONCURRENT=4 caps bursts, and
# REFLECT_WALL_TIMEOUT=900 because mental-model refreshes overran the 300s default.
# `docker start` keeps an existing container's flags: remove it to apply changes here.
# Never `docker commit` this container: its env, including the API key, enters the image.
# Start Hindsight: localhost-only, digest-pinned (v1.1.0), key passed at runtime
hindsight-up: hindsight-autostart
    docker start hindsight 2>/dev/null || HINDSIGHT_API_LLM_API_KEY="${OPENROUTER_API_KEY:?OPENROUTER_API_KEY is not set}" docker run -d --name hindsight --restart unless-stopped \
        -p 127.0.0.1:8888:8888 -p '[::1]:8888:8888' \
        -p 127.0.0.1:9999:9999 -p '[::1]:9999:9999' \
        -e HINDSIGHT_API_LLM_PROVIDER=openrouter \
        -e HINDSIGHT_API_LLM_MODEL=z-ai/glm-5.3-flash \
        -e HINDSIGHT_API_LLM_API_KEY \
        -e HINDSIGHT_API_LLM_TIMEOUT=600 \
        -e HINDSIGHT_API_LLM_MAX_CONCURRENT=4 \
        -e HINDSIGHT_API_REFLECT_WALL_TIMEOUT=900 \
        -v hindsight-data:/home/hindsight/.pg0 \
        ghcr.io/vectorize-io/hindsight@sha256:50311d02b4d5d2b7c5242bd336edf8735df8374eaad496a92f49c83b37d2aa06

# Stop Hindsight (stays stopped until 'just hindsight-up', even after a reboot)
hindsight-down:
    docker stop hindsight

# Register user-scope MCP servers (Context7, Tavily, Hindsight, AgentsView)
mcp:
    #!/usr/bin/env bash
    set -euo pipefail
    command -v claude >/dev/null 2>&1 || { echo "claude CLI not found in PATH"; exit 1; }
    # Store the key values, not ${VAR} references: the desktop app doesn't load
    # ~/.zshrc, so a reference reaches the server unexpanded and every call fails.
    : "${CONTEXT7_API_KEY:?CONTEXT7_API_KEY is not set}" "${TAVILY_API_KEY:?TAVILY_API_KEY is not set}"
    claude mcp remove -s user context7 >/dev/null 2>&1 || true
    claude mcp remove -s user tavily  >/dev/null 2>&1 || true
    claude mcp add -s user context7 \
        -e CONTEXT7_API_KEY="$CONTEXT7_API_KEY" \
        -- npx -y @upstash/context7-mcp@latest
    claude mcp add -s user tavily \
        -e TAVILY_API_KEY="$TAVILY_API_KEY" \
        -- npx -y tavily-mcp@latest
    echo "MCP servers registered (user scope): context7, tavily"
    # Tavily comes only from the standalone server above. The Docker MCP Toolkit
    # gateway (MCP_DOCKER) would otherwise expose a second copy of its tools.
    if docker mcp server ls 2>/dev/null | grep -q '^tavily '; then
        docker mcp server disable tavily >/dev/null && echo "Disabled duplicate Tavily in the Docker MCP gateway"
    fi
    # Hindsight: shared memory bank 'ivr', in the container `just hindsight-up`
    # runs. The integration owns the hooks and MCP server;
    # ~/.hindsight/coding-agent.json owns the routing.
    if docker ps --format '{{{{.Names}}' 2>/dev/null | grep -qx hindsight; then
        if [ -f "$HOME/.hindsight/coding-agent.json" ]; then
            npx -y @vectorize-io/hindsight-coding-agents@0.8.8 install claude-code --server self-hosted --api-url http://localhost:8888
            echo "Hindsight integration registered (bank ivr)"
        else
            echo "~/.hindsight/coding-agent.json is missing — skipping Hindsight so memory cannot fall back to per-repo banks."
        fi
    else
        echo "Hindsight container not running — skipping registration. Run 'just hindsight-up', then rerun 'just mcp'."
    fi
    # AgentsView: read-only session archive, already indexes this harness's
    # sessions from ~/.claude/projects/ alongside Hermes.
    if command -v agentsview >/dev/null 2>&1; then
        claude mcp remove -s user agentsview >/dev/null 2>&1 || true
        claude mcp add -s user agentsview -- agentsview mcp
        echo "MCP server registered (user scope): agentsview"
    else
        echo "agentsview CLI not found — skipping registration. Run 'just install-agentsview', then rerun 'just mcp'."
    fi

# Symlink harness/ entries into ~/.claude and model launchers into ~/.local/bin
link: mcp
    #!/usr/bin/env bash
    set -euo pipefail
    staging="{{ backup_dir }}/linked-originals"
    mkdir -p "$staging"

    link_one() {
        local target="$1" source="$2"
        if [ -L "$target" ]; then
            local current
            current=$(readlink "$target")
            if [ "$current" = "$source" ]; then
                echo "  already linked: $target"
                return 0
            fi
            echo "  replacing symlink: $target (was -> $current)"
            rm "$target"
        elif [ -e "$target" ]; then
            local dest="$staging/$(basename "$target").{{ date_suffix }}"
            echo "  moving existing $(basename "$target") -> $dest"
            mv "$target" "$dest"
        fi
        ln -s "$source" "$target"
        echo "  linked: $target -> $source"
    }

    link_one "{{ claude_dir }}/CLAUDE.md"     "{{ harness_dir }}/CLAUDE.md"
    link_one "{{ claude_dir }}/settings.json" "{{ harness_dir }}/settings.json"
    for d in {{ harness_dirs }}; do
        link_one "{{ claude_dir }}/$d" "{{ harness_dir }}/$d"
    done

    mkdir -p "{{ bin_dir }}"
    for s in {{ launchers }}; do
        link_one "{{ bin_dir }}/$s" "{{ harness_dir }}/models/bin/$s"
    done
    echo "Linked. Run 'just status' to verify."

# Full setup: back up existing config, then link the harness
setup: backup link

# Remove harness symlinks, restore originals from backup, unregister MCP servers
unlink:
    #!/usr/bin/env bash
    set -euo pipefail
    restore_one() {
        local target="$1"
        if [ ! -L "$target" ]; then
            echo "  not a harness symlink: $target"
            return 0
        fi
        rm "$target"
        local name latest
        name=$(basename "$target")
        latest=$(ls -dt "{{ backup_dir }}/linked-originals/$name".* 2>/dev/null | head -1 || true)
        if [ -n "$latest" ]; then
            mv "$latest" "$target"
            echo "  restored: $target"
        else
            echo "  removed: $target (no original to restore)"
        fi
    }
    for d in {{ harness_dirs }}; do
        restore_one "{{ claude_dir }}/$d"
    done
    restore_one "{{ claude_dir }}/CLAUDE.md"
    restore_one "{{ claude_dir }}/settings.json"
    for s in {{ launchers }}; do
        restore_one "{{ bin_dir }}/$s"
    done
    claude mcp remove -s user context7 >/dev/null 2>&1 || true
    claude mcp remove -s user tavily  >/dev/null 2>&1 || true
    echo "Unlinked. Originals (if any) restored from {{ backup_dir }}/linked-originals."

# Show current state: symlinks, claude version, main model, env vars
status:
    #!/usr/bin/env bash
    echo "=== Claude Code ==="
    command -v claude >/dev/null 2>&1 \
        && echo "  version: $(claude --version 2>/dev/null)" \
        || echo "  NOT INSTALLED"
    echo ""
    echo "=== Symlinks (~/.claude) ==="
    for t in CLAUDE.md settings.json {{ harness_dirs }}; do
        target="{{ claude_dir }}/$t"
        if [ -L "$target" ]; then
            echo "  $t -> $(readlink "$target")"
        elif [ -e "$target" ]; then
            echo "  $t: NOT LINKED (real file/dir)"
        else
            echo "  $t: MISSING"
        fi
    done
    echo ""
    echo "=== Model launchers (~/.local/bin) ==="
    for s in {{ launchers }}; do
        if [ -L "{{ bin_dir }}/$s" ]; then
            echo "  $s -> $(readlink "{{ bin_dir }}/$s")"
        else
            echo "  $s: NOT LINKED"
        fi
    done
    echo ""
    echo "=== Main model ==="
    python3 -c "import json; d=json.load(open('{{ harness_dir }}/settings.json')); print('  model:', d.get('model', '(not set)')); print('  advisor:', d.get('advisorModel', '(not set)')); print('  fallback:', d.get('fallbackModel', '(not set)'))" 2>/dev/null \
        || echo "  (settings.json unreadable)"
    echo ""
    echo "=== Environment ==="
    for var in OPENROUTER_API_KEY TAVILY_API_KEY CONTEXT7_API_KEY; do
        if [ -n "${!var:-}" ]; then echo "  $var: set"; else echo "  $var: NOT SET"; fi
    done

# Verify harness structure, linkage, and configuration
test:
    #!/usr/bin/env bash
    set -euo pipefail
    ok=true
    fail() { echo "  FAIL: $1"; ok=false; }
    pass() { echo "  OK: $1"; }
    warn() { echo "  SKIP: $1"; }

    echo "=== Config files ==="
    for f in CLAUDE.md settings.json models-changelog.md; do
        [ -f "{{ harness_dir }}/$f" ] && pass "$f" || fail "$f missing"
    done

    echo ""
    echo "=== Symlinks ==="
    for t in CLAUDE.md settings.json {{ harness_dirs }}; do
        [ -L "{{ claude_dir }}/$t" ] && pass "~/.claude/$t" || fail "~/.claude/$t not linked"
    done
    for s in {{ launchers }}; do
        [ -L "{{ bin_dir }}/$s" ] && pass "$s launcher" || fail "$s launcher not linked"
    done

    echo ""
    echo "=== Agents (10) ==="
    for a in frontend backend architect security qa legal finance researcher content-writer data-generator; do
        [ -f "{{ harness_dir }}/agents/$a.md" ] && pass "$a" || fail "$a missing"
    done

    echo ""
    echo "=== Skills (9) ==="
    for s in brainstorming frontend-design model-scout skill-creator plugin-creator orca-phase pr-briefing agents-vault ocr-review; do
        [ -f "{{ harness_dir }}/skills/$s/SKILL.md" ] && pass "$s" || fail "$s missing"
    done

    echo ""
    echo "=== Commands (4) ==="
    for c in intro onboard briefing merge-prs; do
        [ -f "{{ harness_dir }}/commands/$c.md" ] && pass "$c" || fail "$c missing"
    done

    echo ""
    echo "=== Rules (7) ==="
    for r in python-style typescript-style pr-size-limit claude-tips incidental-finds intercom agent-teams; do
        [ -f "{{ harness_dir }}/rules/$r.md" ] && pass "$r" || fail "$r missing"
    done

    echo ""
    echo "=== Settings ==="
    python3 -c 'import json; d = json.load(open("{{ harness_dir }}/settings.json")); assert d["model"] == "claude-sonnet-5", d.get("model"); assert "advisorModel" in d and "fallbackModel" in d' \
        && pass "settings.json valid, model pinned" \
        || fail "settings.json invalid or model wrong"
    grep -q 'bash-guard.sh' "{{ harness_dir }}/settings.json" && pass "bash-guard hook wired" || fail "bash-guard hook missing"
    [ -x "{{ harness_dir }}/hooks/bash-guard.sh" ] && pass "bash-guard executable" || fail "bash-guard not executable"

    echo ""
    echo "=== Model launchers ==="
    for s in {{ launchers }}; do
        f="{{ harness_dir }}/models/bin/$s"
        if [ -x "$f" ] && bash -n "$f"; then pass "$s"; else fail "$s missing or invalid"; fi
    done
    grep -q 'openrouter.ai/api' "{{ harness_dir }}/models/bin/claude-or" && pass "OpenRouter base URL" || fail "OpenRouter base URL missing"
    grep -q 'z-ai/glm-5.3' "{{ harness_dir }}/models/bin/claude-glm" && pass "glm launcher model" || fail "glm launcher model missing"
    grep -q 'google/gemini-3.7-flash' "{{ harness_dir }}/models/bin/claude-gemini" && pass "gemini launcher model" || fail "gemini launcher model missing"
    grep -q 'apiKeyHelper' "{{ harness_dir }}/models/bin/claude-or" && pass "apiKeyHelper fix" || fail "apiKeyHelper fix missing"
    [ -f "{{ harness_dir }}/models/or-stream-fix.py" ] && pass "or-stream-fix proxy file" || fail "or-stream-fix proxy missing"
    python3 -c "import ast; ast.parse(open('{{ harness_dir }}/models/or-stream-fix.py').read())" \
        && pass "or-stream-fix syntax" || fail "or-stream-fix syntax invalid"
    grep -q 'via-proxy' "{{ harness_dir }}/models/bin/claude-gemini" && pass "gemini proxy routing" || fail "gemini proxy routing missing"

    echo ""
    echo "=== MCP servers ==="
    claude mcp list 2>/dev/null | grep -q context7 && pass "context7 registered" || fail "context7 not registered"
    claude mcp list 2>/dev/null | grep -q '^tavily:' && pass "tavily registered" || fail "tavily not registered"
    docker mcp server ls 2>/dev/null | grep -q '^tavily ' \
        && fail "tavily also enabled in the Docker MCP gateway (run 'just mcp')" || pass "tavily not duplicated in Docker MCP gateway"
    claude mcp list 2>/dev/null | grep -q '^claude.ai Tavily:' \
        && warn "claude.ai Tavily connector also loaded (disconnect it on claude.ai unless you use Tavily there)" || true
    if docker ps --format '{{{{.Names}}' 2>/dev/null | grep -qx hindsight; then
        claude mcp list 2>/dev/null | grep -q hindsight && pass "hindsight registered" || fail "hindsight container is up but MCP not registered (run 'just mcp')"
    else
        warn "hindsight container not running (optional — run 'just hindsight-up')"
    fi
    if command -v agentsview >/dev/null 2>&1; then
        claude mcp list 2>/dev/null | grep -q agentsview && pass "agentsview registered" || fail "agentsview installed but MCP not registered (run 'just mcp')"
    else
        warn "agentsview CLI not installed (optional — run 'just install-agentsview')"
    fi

    echo ""
    echo "=== OCR review CLI ==="
    if command -v ocr >/dev/null 2>&1; then
        pass "ocr CLI installed ($(ocr --version 2>/dev/null | head -1))"
    else
        warn "ocr CLI not installed (run 'just install-ocr')"
    fi

    echo ""
    if $ok; then echo "All checks passed."; else echo "Some checks failed."; exit 1; fi

# Check required environment variables
check-env:
    #!/usr/bin/env bash
    ok=true
    for var in OPENROUTER_API_KEY TAVILY_API_KEY CONTEXT7_API_KEY; do
        if [ -z "${!var:-}" ]; then
            echo "MISSING: $var"
            ok=false
        else
            echo "OK: $var"
        fi
    done
    $ok || { echo ""; echo "Set missing vars in your shell profile (~/.zshrc)."; exit 1; }
