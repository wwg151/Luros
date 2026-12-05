import LurosCore
import LurosProtocol
import ObjectiveC.runtime
import UIKit

/// App-side executor for the plugin `native` capability. Runs on the main
/// actor; every mutation is tagged with the owning plugin so disabling,
/// uninstalling, revoking the grant or flipping the master switch restores
/// everything (swizzles, injected views, constraints, observers, handles).
@MainActor
final class PluginNativeExecutor {
    static let shared = PluginNativeExecutor()

    /// (pluginID, subscriptionOrHookID, payload) → host → JS.
    var onEvent: ((String, String, JSONValue) -> Void)?
    var onLog: ((String, String, String) -> Void)?

    private var nextHandle: Int64 = 1
    private var created: [Int64: NSObject] = [:]
    private var queried = NSMapTable<NSNumber, NSObject>.strongToWeakObjects()
    private var ownedByPlugin: [String: Set<Int64>] = [:]
    private var injected: [(pluginID: String, view: UIView)] = []
    private var injectedLayers: [(pluginID: String, layer: CALayer)] = []
    private var constraints: [(pluginID: String, handle: Int64, constraint: NSLayoutConstraint)] = []
    private var subscriptions: [String: Subscription] = [:]
    private var opStamps: [String: [TimeInterval]] = [:]

    private let objectCap = 256
    private let opsPerSecond = 60.0

    private final class Subscription {
        let pluginID: String
        let handle: Int64?
        let remove: () -> Void
        init(pluginID: String, handle: Int64?, remove: @escaping () -> Void) {
            self.pluginID = pluginID
            self.handle = handle
            self.remove = remove
        }
    }

    private init() {
        PluginNativeSwizzle.shared.onFire = { [weak self] pluginID, hookID, args in
            self?.onEvent?(pluginID, hookID, .object(["args": .array(args)]))
        }
    }

    // MARK: Entry

    func execute(pluginID: String, op: String, params: JSONValue) async throws -> JSONValue {
        guard PluginStore.shared.nativeMasterEnabled else {
            throw LurosError(.unavailable, "Native capability is turned off")
        }
        guard PluginStore.shared.nativeGranted(pluginID: pluginID) else {
            throw LurosError(.unavailable, "Plugin has not been granted the native capability")
        }
        guard rateAllow(pluginID) else {
            throw LurosError(.unavailable, "Native op rate limit exceeded")
        }
        let obj = params.objectValue ?? [:]
        switch op {
        case PluginNativeOp.query: return query(obj)
        case PluginNativeOp.tree: return tree(obj)
        case PluginNativeOp.layerTree: return try layerTree(obj)
        case PluginNativeOp.create: return try create(pluginID: pluginID, obj)
        case PluginNativeOp.set: return try set(obj)
        case PluginNativeOp.add: return try add(pluginID: pluginID, obj)
        case PluginNativeOp.remove: return try remove(pluginID: pluginID, obj)
        case PluginNativeOp.constrain: return try constrain(pluginID: pluginID, obj)
        case PluginNativeOp.animate: return try animate(obj)
        case PluginNativeOp.subscribe: return try subscribe(pluginID: pluginID, obj)
        case PluginNativeOp.unsubscribe: return unsubscribe(obj)
        case PluginNativeOp.invoke: return try invoke(pluginID: pluginID, obj)
        case PluginNativeOp.hook: return hook(pluginID: pluginID, obj)
        case PluginNativeOp.unhook: return unhook(pluginID: pluginID, obj)
        case PluginNativeOp.release: return release(obj)
        case PluginNativeOp.restore:
            restore(pluginID: pluginID)
            return .object(["ok": .bool(true)])
        default:
            throw LurosError(.badRequest, "Unknown native op \(op)")
        }
    }

    /// Restore everything a plugin owns. Called on disable/uninstall/revoke and
    /// by the master switch (for every plugin).
    @objc dynamic func restore(pluginID: String) {
        PluginNativeSwizzle.shared.restore(pluginID: pluginID)
        for sub in subscriptions.values where sub.pluginID == pluginID { sub.remove() }
        subscriptions = subscriptions.filter { $0.value.pluginID != pluginID }
        for entry in injected where entry.pluginID == pluginID { entry.view.removeFromSuperview() }
        injected.removeAll { $0.pluginID == pluginID }
        for entry in injectedLayers where entry.pluginID == pluginID { entry.layer.removeFromSuperlayer() }
        injectedLayers.removeAll { $0.pluginID == pluginID }
        for entry in constraints where entry.pluginID == pluginID { entry.constraint.isActive = false }
        constraints.removeAll { $0.pluginID == pluginID }
        if let handles = ownedByPlugin[pluginID] {
            for handle in handles { created[handle] = nil }
        }
        ownedByPlugin[pluginID] = nil
        onLog?(pluginID, "info", "native: restored all injected views, layers, hooks and observers")
    }

    @objc dynamic func restoreAll() {
        PluginNativeSwizzle.shared.restoreAll()
        for sub in subscriptions.values { sub.remove() }
        subscriptions.removeAll()
        for entry in injected { entry.view.removeFromSuperview() }
        injected.removeAll()
        for entry in injectedLayers { entry.layer.removeFromSuperlayer() }
        injectedLayers.removeAll()
        for entry in constraints { entry.constraint.isActive = false }
        constraints.removeAll()
        created.removeAll()
        ownedByPlugin.removeAll()
    }

    /// Drop everything belonging to plugins that are no longer enabled and
    /// granted, or when the master switch is off. Covers disables that arrive
    /// from the standalone host rather than from app-side Settings.
    @objc dynamic func sweepRestores() {
        let state = PluginStore.shared.readState()
        guard state.nativeMasterOn else {
            restoreAll()
            return
        }
        var owned = Set(ownedByPlugin.keys)
        owned.formUnion(injected.map(\.pluginID))
        owned.formUnion(subscriptions.values.map(\.pluginID))
        owned.formUnion(PluginNativeSwizzle.shared.pluginIDs)
        for pluginID in owned {
            let entry = state.entry(for: pluginID)
            if entry?.enabled != true || entry?.nativeGranted != true {
                restore(pluginID: pluginID)
            }
        }
    }

    // MARK: Handles & quotas

    private func register(_ object: NSObject, pluginID: String, weak: Bool = false) -> Int64 {
        let handle = nextHandle
        nextHandle += 1
        if weak {
            queried.setObject(object, forKey: NSNumber(value: handle))
        } else {
            guard (ownedByPlugin[pluginID]?.count ?? 0) < objectCap else { return -1 }
            created[handle] = object
            ownedByPlugin[pluginID, default: []].insert(handle)
        }
        return handle
    }

    private func resolve(_ handle: Int64) -> NSObject? {
        if let object = created[handle] { return object }
        return queried.object(forKey: NSNumber(value: handle))
    }

    private func handleJSON(_ obj: [String: JSONValue]) -> Int64? {
        if let number = obj["handle"]?.doubleValue { return Int64(number) }
        return nil
    }

    private func rateAllow(_ pluginID: String) -> Bool {
        let now = Date().timeIntervalSinceReferenceDate
        var stamps = opStamps[pluginID] ?? []
        stamps.removeAll { now - $0 > 1.0 }
        guard Double(stamps.count) < opsPerSecond else { return false }
        stamps.append(now)
        opStamps[pluginID] = stamps
        return true
    }

    // MARK: Query

    private func roots(_ obj: [String: JSONValue]) -> [UIView] {
        if let handle = handleJSON(obj), let view = resolve(handle) as? UIView { return [view] }
        return UIApplication.shared.windows
    }

    private func matches(_ view: UIView, _ match: [String: JSONValue]) -> Bool {
        let className = NSStringFromClass(type(of: view))
        if let name = match["className"]?.stringValue, !Self.classMatches(className, name) { return false }
        if let suffix = match["classSuffix"]?.stringValue, !className.hasSuffix(suffix) { return false }
        if let fragment = match["classContains"]?.stringValue, !className.contains(fragment) { return false }
        if let identifier = match["identifier"]?.stringValue, view.accessibilityIdentifier != identifier { return false }
        if let text = match["text"]?.stringValue, Self.text(of: view) != text { return false }
        if let pattern = match["regex"]?.stringValue {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let text = Self.text(of: view)
            else { return false }
            let range = NSRange(text.startIndex..., in: text)
            guard regex.firstMatch(in: text, range: range) != nil else { return false }
        }
        if let predicate = match["predicate"]?.stringValue {
            let format = NSPredicate(format: predicate)
            guard format.evaluate(with: view) else { return false }
        }
        return true
    }

    /// `className` matches the full runtime name, or the Objective-C-visible
    /// base name when it carries no module: a Swift class is `Luros.ComposerView`
    /// and a plugin should not have to guess the module. `classSuffix` and
    /// `classContains` match a fragment of the full name.
    @objc dynamic static func classMatches(_ actual: String, _ wanted: String) -> Bool {
        if actual == wanted { return true }
        guard !wanted.contains(".") else { return false }
        return actual.split(separator: ".").last.map(String.init) == wanted
    }

    static func text(of view: UIView) -> String? {
        if let label = view as? UILabel { return label.text }
        if let textView = view as? UITextView { return textView.text }
        if let button = view as? UIButton { return button.title(for: .normal) }
        if let field = view as? UITextField { return field.text }
        return nil
    }

    private func query(_ obj: [String: JSONValue]) -> JSONValue {
        let match = obj["match"]?.objectValue ?? [:]
        let limit = min(Int(obj["limit"]?.doubleValue ?? 200), 1000)
        var results: [JSONValue] = []
        var stack = roots(obj)
        while let view = stack.popLast() {
            if matches(view, match) {
                let handle = register(view, pluginID: obj["pluginID"]?.stringValue ?? "", weak: true)
                results.append(descriptor(view, handle: handle))
                if results.count >= limit { break }
            }
            stack.append(contentsOf: view.subviews)
        }
        return .object(["views": .array(results)])
    }

    private func tree(_ obj: [String: JSONValue]) -> JSONValue {
        let maxDepth = Int(obj["depth"]?.doubleValue ?? 64)
        let includeLayers = obj["layers"]?.boolValue == true
        func walk(_ view: UIView, _ depth: Int) -> JSONValue {
            var node = descriptor(view, handle: nil)
            var fields = node.objectValue ?? [:]
            if includeLayers {
                fields["layer"] = .object(PluginNativeValues.describeLayer(view.layer))
            }
            if depth < maxDepth, !view.subviews.isEmpty {
                fields["children"] = .array(view.subviews.map { walk($0, depth + 1) })
            }
            node = .object(fields)
            return node
        }
        return .object(["windows": .array(roots(obj).map { walk($0, 0) })])
    }

    /// Read-only self-check: the layer a handle names (a view's own layer when
    /// the handle is a view) and its sublayers, with the paint properties as
    /// they really are. A plugin can prove its geometry and colors landed
    /// without asking the user to look at the screen.
    private func layerTree(_ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle) else {
            throw LurosError(.badRequest, "Missing handle")
        }
        guard let layer = (object as? CALayer) ?? (object as? UIView)?.layer else {
            throw LurosError(.badRequest, "Handle is neither a layer nor a view")
        }
        let maxDepth = min(Int(obj["depth"]?.doubleValue ?? 8), 64)
        return .object(["layer": layerNode(layer, handle: handle, depth: 0, maxDepth: maxDepth)])
    }

    private func layerNode(_ layer: CALayer, handle: Int64?, depth: Int, maxDepth: Int) -> JSONValue {
        var fields = PluginNativeValues.describeLayer(layer)
        if let handle { fields["handle"] = .number(Double(handle)) }
        if depth < maxDepth, let children = layer.sublayers, !children.isEmpty {
            fields["children"] = .array(children.map { child in
                layerNode(child, handle: register(child, pluginID: "", weak: true), depth: depth + 1, maxDepth: maxDepth)
            })
        }
        return .object(fields)
    }

    private func descriptor(_ view: UIView, handle: Int64?) -> JSONValue {
        var obj: [String: JSONValue] = [
            "class": .string(NSStringFromClass(type(of: view))),
            "frame": PluginNativeValues.encode(view.frame),
            "bounds": PluginNativeValues.encode(view.bounds),
            "center": PluginNativeValues.encode(view.center),
            "alpha": .number(Double(view.alpha)),
            "hidden": .bool(view.isHidden),
            "interactive": .bool(view.isUserInteractionEnabled),
            "transform": PluginNativeValues.encode(view.transform),
        ]
        if let handle { obj["handle"] = .number(Double(handle)) }
        if let identifier = view.accessibilityIdentifier { obj["identifier"] = .string(identifier) }
        if let text = Self.text(of: view) { obj["text"] = .string(text) }
        return .object(obj)
    }

    // MARK: Define

    private func create(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let className = obj["class"]?.stringValue, let cls = NSClassFromString(className) as? NSObject.Type else {
            throw LurosError(.badRequest, "Unknown class")
        }
        var error: NSString?
        let object = PluginNativeExceptionGuard.catching({
            cls.init()
        }, error: &error)
        if let error { throw LurosError(.internal, String(error)) }
        guard let createdObject = object as? NSObject else {
            throw LurosError(.badRequest, "Class is not instantiable")
        }
        let handle = register(createdObject, pluginID: pluginID)
        guard handle >= 0 else { throw LurosError(.unavailable, "Object quota exceeded") }
        if let view = createdObject as? UIView {
            view.isUserInteractionEnabled = obj["interactive"]?.boolValue ?? true
            injected.append((pluginID, view))
        }
        if let layer = createdObject as? CALayer {
            injectedLayers.append((pluginID, layer))
        }
        return .object(["handle": .number(Double(handle))])
    }

    private func set(_ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle),
              var key = obj["key"]?.stringValue
        else { throw LurosError(.badRequest, "Missing handle or key") }
        let json = obj["value"] ?? .null
        let hint = obj["hint"]?.stringValue
        // `layer.fillColor` on a view handle means the view's own layer, whose
        // CG-typed properties need the same treatment.
        var target = object
        if key.hasPrefix("layer."), let view = object as? UIView {
            target = view.layer
            key = String(key.dropFirst("layer.".count))
        }
        // A layer's CG-typed properties are not object properties: KVC would
        // hand setFillColor: a UIColor and the layer would paint nothing,
        // without raising. Assign those through their real types.
        if let layer = target as? CALayer,
           PluginNativeValues.applyLayerValue(layer, key: key, json: json, hint: hint) {
            return .object(["ok": .bool(true), "value": PluginNativeValues.readLayerValue(layer, key: key)])
        }
        let value = PluginNativeValues.decode(json, as: hint ?? PluginNativeValues.hint(forKey: key))
        var error: NSString?
        PluginNativeExceptionGuard.catching({
            target.setValue(value, forKey: key)
            return NSObject()
        }, error: &error)
        if let error { throw LurosError(.internal, String(error)) }
        return .object(["ok": .bool(true)])
    }

    private func add(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let parentHandle = handleJSON(obj), let parent = resolve(parentHandle),
              let childHandle = obj["child"]?.doubleValue.map(Int64.init), let child = resolve(childHandle)
        else { throw LurosError(.badRequest, "Missing parent or child") }
        let index = obj["index"]?.doubleValue.map(Int.init)
        let children: Int
        if let stack = parent as? UIStackView, let view = child as? UIView {
            if let index { stack.insertArrangedSubview(view, at: index) } else { stack.addArrangedSubview(view) }
            children = stack.arrangedSubviews.count
        } else if let view = parent as? UIView, let sub = child as? UIView {
            if let index {
                view.insertSubview(sub, at: index)
            } else {
                view.addSubview(sub)
            }
            children = view.subviews.count
        } else if let layer = parent as? CALayer, let sub = child as? CALayer {
            if let index {
                layer.insertSublayer(sub, at: UInt32(index))
            } else {
                layer.addSublayer(sub)
            }
            children = layer.sublayers?.count ?? 0
        } else if let view = parent as? UIView, let sub = child as? CALayer {
            if let index {
                view.layer.insertSublayer(sub, at: UInt32(index))
            } else {
                view.layer.addSublayer(sub)
            }
            children = view.layer.sublayers?.count ?? 0
        } else {
            throw LurosError(.badRequest, "Unsupported parent/child combination")
        }
        // The count after the add, so a plugin can prove the child landed.
        return .object([
            "ok": .bool(true),
            "children": .number(Double(children)),
            "parentClass": .string(NSStringFromClass(type(of: parent))),
        ])
    }

    private func remove(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle) else {
            throw LurosError(.badRequest, "Missing handle")
        }
        if obj["release"]?.boolValue == true {
            let freed = releaseTree(pluginID: pluginID, handle: handle)
            return .object(["ok": .bool(true), "released": .number(Double(freed))])
        }
        if let view = object as? UIView { view.removeFromSuperview() }
        if let layer = object as? CALayer { layer.removeFromSuperlayer() }
        return .object(["ok": .bool(true)])
    }

    /// Detach a subtree and reclaim every handle this plugin owns inside it,
    /// plus observers attached to it, so repeated rebuilds cannot exhaust the
    /// per-plugin object quota.
    @objc dynamic func releaseTree(pluginID: String, handle: Int64) -> Int {
        guard let root = resolve(handle) else { return 0 }
        let ids = subtreeObjects(root)
        // Drop the tracking entries while the objects are still alive, so a
        // rebuild loop neither retains detached views nor grows these arrays.
        injected.removeAll { ids.contains(ObjectIdentifier($0.view)) }
        injectedLayers.removeAll { ids.contains(ObjectIdentifier($0.layer)) }
        constraints.removeAll { entry in
            guard let object = resolve(entry.handle), ids.contains(ObjectIdentifier(object)) else { return false }
            entry.constraint.isActive = false
            return true
        }
        var freed = 0
        for (entryHandle, object) in created where ids.contains(ObjectIdentifier(object)) {
            guard ownedByPlugin[pluginID]?.contains(entryHandle) == true else { continue }
            created[entryHandle] = nil
            ownedByPlugin[pluginID]?.remove(entryHandle)
            freed += 1
        }
        for key in queried.keyEnumerator().allObjects {
            guard let number = key as? NSNumber, let object = queried.object(forKey: number) else { continue }
            if ids.contains(ObjectIdentifier(object)) {
                queried.removeObject(forKey: number)
            }
        }
        for (subID, sub) in subscriptions {
            guard let subHandle = sub.handle, let object = resolve(subHandle) else { continue }
            if ids.contains(ObjectIdentifier(object)) {
                sub.remove()
                subscriptions[subID] = nil
            }
        }
        if let view = root as? UIView { view.removeFromSuperview() }
        if let layer = root as? CALayer { layer.removeFromSuperlayer() }
        return freed
    }

    private func subtreeObjects(_ root: NSObject) -> Set<ObjectIdentifier> {
        var ids: Set<ObjectIdentifier> = []
        var stack: [NSObject] = [root]
        while let object = stack.popLast() {
            ids.insert(ObjectIdentifier(object))
            if let view = object as? UIView {
                stack.append(contentsOf: view.subviews)
                stack.append(view.layer)
            }
            if let layer = object as? CALayer {
                stack.append(contentsOf: layer.sublayers ?? [])
            }
        }
        return ids
    }

    private func constrain(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let view = resolve(handle) as? UIView,
              let anchorName = obj["anchor"]?.stringValue
        else { throw LurosError(.badRequest, "Missing handle or anchor") }
        let other = obj["toHandle"]?.doubleValue.map(Int64.init).flatMap { resolve($0) as? UIView }
        let otherView = other ?? view.superview ?? view
        let otherAnchor = obj["toAnchor"]?.stringValue ?? anchorName
        let constant = obj["constant"]?.doubleValue ?? 0
        let constraint: NSLayoutConstraint
        if let lhs = yAxisAnchor(view, anchorName), let rhs = yAxisAnchor(otherView, otherAnchor) {
            constraint = lhs.constraint(equalTo: rhs, constant: constant)
        } else if let lhs = xAxisAnchor(view, anchorName), let rhs = xAxisAnchor(otherView, otherAnchor) {
            constraint = lhs.constraint(equalTo: rhs, constant: constant)
        } else if let lhs = dimensionAnchor(view, anchorName), let rhs = dimensionAnchor(otherView, otherAnchor) {
            constraint = lhs.constraint(equalTo: rhs, constant: constant)
        } else {
            throw LurosError(.badRequest, "Unknown or mismatched anchor")
        }
        constraint.priority = UILayoutPriority(Float(obj["priority"]?.doubleValue ?? 1000))
        constraint.isActive = obj["active"]?.boolValue ?? true
        constraints.append((pluginID, handle, constraint))
        view.translatesAutoresizingMaskIntoConstraints = false
        return .object(["ok": .bool(true)])
    }

    private func yAxisAnchor(_ view: UIView, _ name: String) -> NSLayoutYAxisAnchor? {
        switch name {
        case "top": return view.topAnchor
        case "bottom": return view.bottomAnchor
        case "centerY": return view.centerYAnchor
        default: return nil
        }
    }

    private func xAxisAnchor(_ view: UIView, _ name: String) -> NSLayoutXAxisAnchor? {
        switch name {
        case "leading": return view.leadingAnchor
        case "trailing": return view.trailingAnchor
        case "left": return view.leftAnchor
        case "right": return view.rightAnchor
        case "centerX": return view.centerXAnchor
        default: return nil
        }
    }

    private func dimensionAnchor(_ view: UIView, _ name: String) -> NSLayoutDimension? {
        switch name {
        case "width": return view.widthAnchor
        case "height": return view.heightAnchor
        default: return nil
        }
    }

    private func animate(_ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle) else {
            throw LurosError(.badRequest, "Missing handle")
        }
        let layer = (object as? UIView)?.layer ?? (object as? CALayer)
        guard let layer else { throw LurosError(.badRequest, "Not animatable") }
        let duration = obj["duration"]?.doubleValue ?? 0.3
        let keyPath = obj["keyPath"]?.stringValue ?? "opacity"
        let begin = obj["begin"]?.doubleValue ?? 0
        let fillMode = CAMediaTimingFillMode(rawValue: obj["fill"]?.stringValue ?? "both")
        let timingName = obj["timing"]?.stringValue
        let timingFunction = timingName.map { CAMediaTimingFunction(name: CAMediaTimingFunctionName(rawValue: $0)) }
        // An animation on a CG-typed key path needs the CG value too: a UIColor
        // in `toValue` interpolates nothing, exactly as in `set`.
        let hint = obj["hint"]?.stringValue ?? PluginNativeValues.hint(forKey: keyPath)
        func animationValue(_ json: JSONValue) -> Any? {
            let decoded = PluginNativeValues.decode(json, as: hint)
            if let color = decoded as? UIColor { return color.cgColor }
            return decoded
        }
        func configure(_ animation: CAPropertyAnimation) {
            animation.duration = duration
            animation.beginTime = CACurrentMediaTime() + begin
            animation.fillMode = fillMode
            if let timingFunction { animation.timingFunction = timingFunction }
        }
        if obj["values"]?.arrayValue != nil {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = obj["values"]?.arrayValue?.map { animationValue($0) as Any } ?? []
            animation.keyTimes = obj["keyTimes"]?.arrayValue?.compactMap(\.doubleValue).map { NSNumber(value: $0) }
            configure(animation)
            layer.add(animation, forKey: obj["id"]?.stringValue)
        } else {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = animationValue(obj["from"] ?? .null)
            animation.toValue = animationValue(obj["to"] ?? .null)
            animation.autoreverses = obj["autoreverses"]?.boolValue ?? false
            animation.repeatCount = obj["repeat"]?.doubleValue.map(Float.init) ?? 0
            configure(animation)
            layer.add(animation, forKey: obj["id"]?.stringValue)
        }
        return .object(["ok": .bool(true)])
    }

    // MARK: Events

    private func subscribe(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let event = obj["event"]?.stringValue else { throw LurosError(.badRequest, "Missing event") }
        let subID = obj["id"]?.stringValue ?? UUID().uuidString.lowercased()
        let fire: (JSONValue) -> Void = { [weak self] payload in self?.onEvent?(pluginID, subID, payload) }
        let remove: () -> Void
        var targetHandle: Int64?
        switch event {
        case "tap", "pan":
            guard let handle = handleJSON(obj), let view = resolve(handle) as? UIView else {
                throw LurosError(.badRequest, "Missing handle")
            }
            targetHandle = handle
            let recognizer: UIGestureRecognizer
            if event == "tap" {
                recognizer = UITapGestureRecognizer()
            } else {
                recognizer = UIPanGestureRecognizer()
            }
            let proxy = GestureProxy { gesture in
                var payload: [String: JSONValue] = ["state": .string(Self.stateName(gesture.state))]
                if let pan = gesture as? UIPanGestureRecognizer {
                    let translation = pan.translation(in: view)
                    payload["translation"] = PluginNativeValues.encode(translation)
                }
                fire(.object(payload))
            }
            recognizer.addTarget(proxy, action: #selector(GestureProxy.fire(_:)))
            view.addGestureRecognizer(recognizer)
            remove = {
                _ = proxy
                view.removeGestureRecognizer(recognizer)
            }
        case "valueChanged":
            guard let handle = handleJSON(obj), let control = resolve(handle) as? UIControl else {
                throw LurosError(.badRequest, "Missing handle")
            }
            targetHandle = handle
            let action = UIAction { control in
                fire(.object(["value": PluginNativeValues.encode(control.perform(NSSelectorFromString("value"))?.takeUnretainedValue())]))
            }
            control.addAction(action, for: .valueChanged)
            remove = { control.removeAction(action, for: .valueChanged) }
        case "kvo":
            guard let handle = handleJSON(obj), let object = resolve(handle), let keyPath = obj["keyPath"]?.stringValue else {
                throw LurosError(.badRequest, "Missing handle or keyPath")
            }
            targetHandle = handle
            let observer = KVOObserver { change in
                fire(.object(["new": PluginNativeValues.encode(change[.newKey]), "old": PluginNativeValues.encode(change[.oldKey])]))
            }
            object.addObserver(observer, forKeyPath: keyPath, options: [.new, .old], context: nil)
            remove = { object.removeObserver(observer, forKeyPath: keyPath) }
            subscriptions[subID] = Subscription(pluginID: pluginID, handle: targetHandle, remove: remove)
            return .object(["id": .string(subID)])
        case "notification":
            guard let name = obj["name"]?.stringValue else { throw LurosError(.badRequest, "Missing name") }
            let token = NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { note in
                fire(.object(["name": .string(name), "object": PluginNativeValues.encode(note.object)]))
            }
            remove = { NotificationCenter.default.removeObserver(token) }
        case "displayLink":
            let proxy = DisplayLinkProxy { fire(.object(["timestamp": .number(CACurrentMediaTime())])) }
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
            link.add(to: .main, forMode: .common)
            remove = { link.invalidate() }
        default:
            throw LurosError(.badRequest, "Unknown event \(event)")
        }
        subscriptions[subID] = Subscription(pluginID: pluginID, handle: targetHandle, remove: remove)
        return .object(["id": .string(subID)])
    }

    private func unsubscribe(_ obj: [String: JSONValue]) -> JSONValue {
        guard let subID = obj["id"]?.stringValue, let sub = subscriptions[subID] else {
            return .object(["ok": .bool(false)])
        }
        sub.remove()
        subscriptions[subID] = nil
        return .object(["ok": .bool(true)])
    }

    static func stateName(_ state: UIGestureRecognizer.State) -> String {
        switch state {
        case .began: return "began"
        case .changed: return "changed"
        case .ended: return "ended"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        default: return "possible"
        }
    }

    // MARK: Reflection & hooks

    private func invoke(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        let target: NSObject
        if let handle = handleJSON(obj), let object = resolve(handle) {
            target = object
        } else if let className = obj["class"]?.stringValue, let cls = NSClassFromString(className) {
            target = unsafeBitCast(cls, to: NSObject.self)
        } else {
            throw LurosError(.badRequest, "Missing handle or class")
        }
        guard let selectorName = obj["selector"]?.stringValue else { throw LurosError(.badRequest, "Missing selector") }
        let selector = NSSelectorFromString(selectorName)
        guard target.responds(to: selector) else { throw LurosError(.badRequest, "Does not respond to \(selectorName)") }
        let signature = obj["signature"]?.stringValue ?? "v"
        let args = obj["args"]?.arrayValue ?? []
        let imp = target.method(for: selector)
        var error: NSString?
        var result: Any?
        PluginNativeExceptionGuard.catching({
            switch signature {
            case "v":
                unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Void).self)(target, selector)
            case "o":
                result = unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> AnyObject?).self)(target, selector)
            case "vo":
                let arg = PluginNativeValues.decode(args.first ?? .null, as: obj["hint"]?.stringValue) as AnyObject?
                unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)(target, selector, arg)
            case "vd":
                let arg = args.first?.doubleValue ?? 0
                unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector, Double) -> Void).self)(target, selector, arg)
            default:
                error = NSString(string: "Unsupported signature \(signature)")
            }
            return NSObject()
        }, error: &error)
        if let error { throw LurosError(.internal, String(error)) }
        var response: [String: JSONValue] = ["result": PluginNativeValues.encode(result)]
        if let object = result as? NSObject {
            let handle = register(object, pluginID: pluginID, weak: true)
            if handle >= 0 { response["handle"] = .number(Double(handle)) }
        }
        return .object(response)
    }

    private func hook(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        let hookID = obj["id"]?.stringValue ?? UUID().uuidString.lowercased()
        let message = PluginNativeSwizzle.shared.hook(
            pluginID: pluginID,
            hookID: hookID,
            className: obj["class"]?.stringValue ?? "",
            selectorName: obj["selector"]?.stringValue ?? "",
            mode: obj["mode"]?.stringValue ?? "after",
            signature: obj["signature"]?.stringValue ?? "v"
        )
        if let message { return .object(["error": .string(message)]) }
        return .object(["id": .string(hookID)])
    }

    private func unhook(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        guard let hookID = obj["id"]?.stringValue else { return .object(["ok": .bool(false)]) }
        return .object(["ok": .bool(PluginNativeSwizzle.shared.unhook(pluginID: pluginID, hookID: hookID))])
    }

    private func release(_ obj: [String: JSONValue]) -> JSONValue {
        guard let handle = handleJSON(obj) else { return .object(["ok": .bool(false)]) }
        created[handle] = nil
        queried.removeObject(forKey: NSNumber(value: handle))
        for (plugin, handles) in ownedByPlugin {
            if handles.contains(handle) {
                ownedByPlugin[plugin] = handles.subtracting([handle])
            }
        }
        return .object(["ok": .bool(true)])
    }
}

/// Gesture target that forwards recognizer callbacks to a closure. Retained by
/// the subscription's remove closure (recognizers do not retain their target).
private final class GestureProxy: NSObject {
    private let handler: (UIGestureRecognizer) -> Void
    init(handler: @escaping (UIGestureRecognizer) -> Void) { self.handler = handler }
    @objc func fire(_ gesture: UIGestureRecognizer) { handler(gesture) }
}

/// KVO bridge that forwards changes to a closure.
private final class KVOObserver: NSObject {
    private let handler: ([NSKeyValueChangeKey: Any]) -> Void
    init(handler: @escaping ([NSKeyValueChangeKey: Any]) -> Void) { self.handler = handler }
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        handler(change ?? [:])
    }
}

/// CADisplayLink target that forwards ticks to a closure.
private final class DisplayLinkProxy: NSObject {
    private let handler: () -> Void
    init(handler: @escaping () -> Void) { self.handler = handler }
    @objc func tick() { handler() }
}