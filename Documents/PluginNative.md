# Plugin native capability (`ctx.native`)

Luros plugins run JavaScript in an isolated mobile host (`Luros --plugin-host`,
or in-process when `lurosd` is absent). The declarative surface (`ctx.ui.*`,
`ctx.tools`, `ctx.hooks`) is unchanged. The **native capability** adds a
bidirectional channel into the app so a plugin can inspect and modify the real
UIKit view tree, define views/layers/animations, subscribe to events, and hook
Objective-C methods — with per-plugin grant, a global kill switch, and full
restore on revoke.

## Enabling

1. Declare the capability in `manifest.json`:
   ```json
   { "capabilities": ["native"] }
   ```
2. On first use call `await ctx.native.requestGrant()`. The app shows a prompt
   listing what the plugin asks for; the answer is persisted.
3. The user can revoke per-plugin in **Settings ▸ Plugins ▸ <plugin> ▸ Native
   Access**, or flip the global **Native Capability** switch in Settings ▸
   Plugins. Revoking, disabling, uninstalling, or turning the master switch off
   restores everything the plugin injected, hooked, constrained or observed.

Without a grant every `ctx.native.*` op rejects; the declarative API keeps
working.

## Transport

The existing length-prefixed JSON-RPC Unix socket is upgraded to a persistent
bidirectional connection: the app sends `registerAppExecutor` and keeps the fd;
the host sends `native.exec` / `native.requestGrant` requests down it and the
app answers with response frames; the app pushes `native.event` frames up it
for executor callbacks. In the in-process fallback the same contract is
dispatched directly to the executor on the main actor. Ops time out (10 s) and
are rate-limited (60 ops/s/plugin) and object-capped (256 live handles/plugin).

## API (all return Promises)

- `requestGrant()` → `Bool`
- `query(match, { limit, handle })` → `{ views: [descriptor] }`. `match` accepts
  `className`, `identifier`, `text`, `regex`, `predicate` (NSPredicate format).
  No node budget; results capped by `limit` (default 200, max 1000).
- `tree({ depth, handle })` → nested window/view descriptors.
- `create({ class, interactive })` → `{ handle }`. Any `UIView`/`CALayer`
  subclass instantiable by name.
- `set(handle, key, value, hint)` — KVC. `hint` selects the codec: `color`,
  `font`, `point`, `size`, `rect`, `transform`, `insets`, `path`.
- `add(parentHandle, childHandle, index?)` — addSubview / insertArrangedSubview
  / addSublayer (UIView→CALayer attaches to `view.layer`).
- `remove(handle, releaseTree?)`, `release(handle)`. `releaseTree` defaults to
  false (detach only). Pass **true whenever you rebuild a subtree**: it detaches
  the root and reclaims every handle this plugin owns inside it (plus observers
  attached to it), returning `{ ok, released }`. Without it, repeated rebuilds
  leak handles until the 256-object per-plugin cap rejects `create`.
- `constrain({ handle, anchor, toHandle, toAnchor, constant, priority, active })`.
- `animate({ handle, keyPath, from, to, duration, values, keyTimes, repeat, autoreverses, begin, fill, timing, id })`
  — CABasicAnimation, or CAKeyframeAnimation when `values` is present. `begin`
  offsets the start (seconds from now), `fill` is a CAMediaTimingFillMode
  (default `both`, so delayed animations hold their from-value), `timing` is a
  CAMediaTimingFunction name (e.g. `easeOut`).
- `subscribe({ handle, event, keyPath, name, id }, handler)` → subscription id.
  `event`: `tap`, `pan`, `valueChanged`, `kvo`, `notification`, `displayLink`.
- `unsubscribe(id)`.
- `invoke({ handle | class, selector, signature, args, hint })` — typed ObjC
  reflection. `signature`: `v`, `o`, `vo`, `vd`. Wrapped in an ObjC `@catch`.
  When the result is an object, the response also carries a weak `handle` for
  it (e.g. `invoke({handle, selector:'layer', signature:'o'})` gives you the
  view's layer handle to subscribe to).
- `hook({ class, selector, mode, signature, id }, handler)` → hook id.
  `mode`: `before`, `after`, `replace`; `signature`: `v`, `o`, `vo`.
  One active hook per (class, selector). `replace` suppresses the original and
  fires the event (JS cannot return a value synchronously).
- `unhook(id)`, `restore()`.

Descriptors carry `handle`, `class`, `frame`, `bounds`, `center`, `alpha`,
`hidden`, `interactive`, `transform`, and `identifier`/`text` when present.
Colors accept semantic names (`label`, `systemGreen`, …), `#RRGGBB[AA]`, or
`{r,g,b,a}`. Paths are command lists: `moveTo`, `lineTo`, `curveTo`/`cubicTo`,
`quadTo`, `close`.

## Safety

- Main-actor execution; ObjC exceptions caught by `PluginNativeExceptionGuard`.
- Per-plugin grant + global master switch; revoke/disable/uninstall/master-off
  restores swizzles (saved IMP), injected views, constraints, observers, handles.
- Audit lines go to the plugin log (`native: …`).
- A `CAShapeLayer` added to a view's layer does not intercept touches, so
  decorative overlays are non-blocking by construction.

## Troubleshooting

- `create` rejects with "Object quota exceeded" once a plugin holds 256 live
  handles; the rejection lands in the plugin log. Rebuild loops must call
  `remove(oldRoot, true)` (or `release` each handle) before creating again.
- Ops reject with "Native op timed out" after 10 s, or "rate limit exceeded"
  above 60 ops/s/plugin; batch work and debounce layout-driven rebuilds.
- "Plugin has not been granted the native capability" / "Native capability is
  turned off": call `requestGrant()` and check Settings ▸ Plugins.

## Example

`Documents/Plugins/examples/composer-vines/` grows a hand-drawn vine around the
composer's glass card (ComposerView inset 10 pt, outset 4 pt): a perimeter
sampled with organic wobble and closed Catmull-Rom cubics, stroke-grown with
`strokeEnd`, leaves anchored at their base and scaled in, corner tendrils and
small flowers, all transforms baked into path points. It subscribes to
`ComposerView.layer` `bounds` (KVO) and re-grows on resize (keyboard, multiline,
approval bar), releasing the previous canvas with `remove(canvas, true)` so the
handle quota stays bounded. See its `backend.js`.