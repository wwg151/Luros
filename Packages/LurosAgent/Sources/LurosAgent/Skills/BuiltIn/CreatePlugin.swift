extension BuiltInSkills {
    static let createPlugin = SkillDocument(
        name: "luros-create-plugin",
        description: "When the user asks to create, edit, debug, or hot-reload a Luros full-stack JS plugin (Tools, Hooks, Prompt injection, WKWebView UI panel, Chat cards, Desktop Pet HUD actions, or background HTTP/timer services).",
        body: """
        # Creating a Luros Full-Stack JS Plugin

        Luros plugins are self-contained folders under `~/Documents/com.fluoxetine.luros/Plugins/<plugin-id>/`
        (or `<jbroot>/var/mobile/Documents/com.fluoxetine.luros/Plugins/<plugin-id>/` on roothide).
        Backend code runs inside an isolated `JavaScriptCore` context in the mobile `Luros --plugin-host`
        process, and UI panels run in a sandboxed `WKWebView` wired to `window.luros`.

        ## 1. Directory Layout

        ```text
        <DataRoot>/Plugins/<plugin-id>/
        ├── manifest.json   # Required metadata, 13-language names/descriptions, settings & UI entry
        ├── backend.js      # CommonJS entry exporting activate(ctx) and optional deactivate()
        └── ui/
            └── index.html  # Optional WKWebView UI panel
        ```

        - `<plugin-id>` must match `^[a-z0-9][a-z0-9._-]{0,94}[a-z0-9]$` (for example `community.device-stats`).
        - Provide 13 languages in `localizedNames` and `localizedDescriptions`:
          `en`, `zh-Hans`, `zh-Hant`, `ja`, `ko`, `de`, `fr`, `es`, `it`, `pt-BR`, `ru`, `ar`, `tr`.

        ## 2. Backend JS API (`activate(ctx)`)

        ```js
        exports.activate = function(ctx) {
          // 1. Register an Agent Tool (may optionally return a rich chat card)
          ctx.tools.register({
            name: "my_plugin_check",
            description: "Inspect something and return a summary card.",
            parameters: {
              type: "object",
              properties: { target: { type: "string" } }
            },
            handler: async function(args, meta) {
              return {
                text: "Done for " + (args.target || "device"),
                card: {
                  title: "Check Report",
                  height: 160,
                  html: "<div style='padding:12px;font-family:-apple-system'>OK</div>"
                }
              };
            }
          });

          // 2. Lifecycle Hooks: PreToolUse, PostToolUse, BeforePrompt, AfterTurn
          ctx.hooks.on("BeforePrompt", function(info) {
            return { prompt: "Always verify plugin logs after reloading." };
          });
          ctx.hooks.on("PreToolUse", function(call) {
            // Return { block: true, reason: "..." } or { arguments: {...} }
            return null;
          });
          ctx.hooks.on("PostToolUse", function(res) {
            // Return { output: "...", card: { title, html, height } }
            return null;
          });

          // 3. UI Panel Bridge (responds to window.luros.invoke(method, payload))
          ctx.ui.onMessage(async function(method, payload) {
            if (method === "ping") return { ok: true, now: Date.now() };
            return { error: "unknown method" };
          });

          // 4. Global Native UI Slots (Declarative, Hot-Reloadable, Zero Compilation)
          // 4a. Composer toolbar item beside the context ring: kind = "ring" | "badge" | "icon"
          ctx.ui.composer.setItem({
            id: "usage_ring",
            kind: "ring",          // "ring", "badge", or "icon"
            title: "Quota",
            progress: 0.42,        // 0.0 .. 1.0 for "ring"
            text: "42",            // center text for "ring" or label for "badge"
            symbol: "gauge",       // SF Symbol for "icon"
            color: "green",        // "accent"|"green"|"orange"|"red"|"purple"|"teal"|"pink"|"gray"|"#RRGGBB"
            order: 10,
            onTap: async function() {
              return { title: "Quota", message: "42% used", openPanel: false };
            }
          });

          // 4b. Global chat top banner
          // ctx.ui.banners.set({ id: "status", title: "Live", detail: "...", actionTitle: "Open", color: "teal", onAction: () => ({ openPanel: true }) });

          // 4c. Global menu mutations: slot = "chat.more" | "settings.more" | "message.actions"
          ctx.ui.menus.add({
            id: "quick_menu",
            slot: "chat.more",
            title: "Quick Snapshot",
            symbol: "waveform.path.ecg",
            order: 10,
            onTap: async function(info) {
              return { title: "Snapshot", message: "Chat: " + (info.chatID || "none") };
            }
          });
          // Also supported: ctx.ui.menus.rename({ id, slot, target, title }) / ctx.ui.menus.hide({ id, slot, target })

          // 4d. Settings page native rows & mutations: section = "chat" | "agent" | "environment" | "other" | "about"
          ctx.ui.settings.addRow({
            id: "live_row",
            section: "environment",
            title: "Plugin Status",
            subtitle: "Healthy",
            symbol: "checkmark.circle",
            order: 10,
            onTap: async function() { return { openPanel: true }; }
          });
          // Toggle switch row: pass toggleValue: true/false and onToggle: ({ value }) => ...
          // Built-in row edits: ctx.ui.settings.overrideRow({ id, target: "about", subtitle: "Custom" })
          // Built-in row hide:  ctx.ui.settings.hideRow({ id, target: "templates" }) (note: "plugins" can never be hidden)

          // 4e. Sidebar dynamic shortcut & global /slash command & imperative toast/alert/panel
          ctx.ui.sidebar.setItem({ id: "quick", title: "Quick Tool", subtitle: "Ready", onTap: () => ({ openPanel: true }) });
          ctx.ui.commands.register({
            name: "ping",
            description: "Run quick plugin ping",
            handler: async function(info) { return { title: "Pong", message: info.arguments || "OK" }; }
          });
          // Imperative global UI from background timers/webhooks:
          // ctx.ui.present.toast("Title", "Message") / .alert("Title", "Message") / .panel()

          // 4f. Universal App-Wide UIKit Engine (works on EVERY screen in Luros, auto-reverts on disable!)
          // Screen lifecycle & live view-tree inspector:
          // var cur = ctx.ui.screens.current();          // { topScreen, title, visibleScreens }
          // ctx.ui.screens.onChange(function(info) { ctx.log.info("Navigated to " + info.topScreen); });
          // var tree = ctx.ui.inspect({ viewClass: "UILabel" }); // inspect live UIView tree of active screen
          //
          // Inject navigation bar items into ANY screen (screen supports "*", "Settings*", "ChatController,AboutViewController"):
          // ctx.ui.navbar.setItem({ id: "nav_btn", screen: "*", position: "right", kind: "ring", title: "Usage", progress: 0.5, text: "50", color: "teal", onTap: () => ({ openPanel: true }) });
          // Universal menu mutations also support slot: "*" or "nav:<ScreenName>" on any screen's UIBarButtonItem menu.
          //
          // Cross-screen draggable window overlays (kind: "ring" | "pill" | "button" | "html"):
          // ctx.ui.overlays.set({ id: "float_ring", screen: "*", kind: "ring", title: "Disk", progress: 0.7, text: "70", color: "orange", anchor: "bottomRight", offsetX: 16, offsetY: 120, draggable: true, onTap: () => ({ openPanel: true }) });
          //
          // Reversible declarative view-tree patches on ANY screen (auto-restores original values on remove/disable):
          // ctx.ui.patch.addTableRow({ id: "sub_row", screen: "AboutViewController", title: "Health", detail: "OK", symbol: "checkmark.circle", onTap: () => ({ title: "Health", message: "All good" }) });
          // ctx.ui.patch.setText({ id: "rename_lbl", screen: "SomeController", targetType: "UILabel", targetText: "Old", value: "New" });
          // ctx.ui.patch.setColor({ id: "tint_btn", screen: "*", targetId: "myButton", color: "purple" });
          // ctx.ui.patch.hide({ id: "hide_el", screen: "SomeController", targetText: "Noise" });
          // ctx.ui.patch.inject({ id: "add_badge", screen: "SomeController", targetType: "UIStackView", kind: "badge", title: "LIVE", color: "green", position: "end", onTap: () => ({ openPanel: true }) });
          //
          // App-wide theme override (auto-reverts on reset/disable):
          // ctx.ui.theme.set({ accentColor: "#7C3AED", navBarTint: "#7C3AED" }); // ctx.ui.theme.reset();

          // 5. Desktop Pet HUD Action & Bubble
          ctx.pet.registerAction({
            id: "quick_check",
            title: "Quick Check",
            icon: "bolt.fill",
            handler: async function() {
              ctx.pet.showBubble("Check complete!", 4);
              return "Check complete!";
            }
          });

          // 6. Background Services & Host Helpers
          // ctx.service.setInterval(fn, ms) / setTimeout(fn, ms)
          // ctx.service.startHttpServer(port, async (req) => ({ status: 200, body: "..." }))
          // ctx.service.triggerAgent({ projectId, prompt })
          // ctx.service.notify({ title, body })
          // ctx.fs: readFile / writeFile / exists / readDir / mkdir / remove
          // ctx.exec.run(command, args, { cwd, timeoutMs })
          // ctx.http.fetch(url, { method, headers, body, timeoutMs })
          // ctx.storage: get / set / delete / keys
          // ctx.config: get / all / onChange
          // ctx.log: info / warn / error
        };
        ```

        ## 3. UI Panel Bridge (`ui/index.html`)

        - `await window.luros.invoke(method, payload)` calls `ctx.ui.onMessage`.
        - CSS variables `--luros-bg`, `--luros-card`, `--luros-fg`, `--luros-muted`, `--luros-accent`, `--luros-border` match the active light/dark theme automatically.

        ## 4. Creator Live Test Loop

        1. Write `manifest.json`, `backend.js`, and optional `ui/index.html` into `<DataRoot>/Plugins/<plugin-id>/`.
        2. Call `luros_plugin_toggle` with `{ plugin_id, enabled: true }` to enable the plugin.
        3. Call `luros_plugin_reload` with `{ plugin_id }` after every edit.
        4. Call `luros_plugin_logs` with `{ plugin_id }` to confirm zero activation errors.
        5. Never use an unguarded variable in any shell `rm -rf` — always spell `${var:?}`.
        """
    )
}
