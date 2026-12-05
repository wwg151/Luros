import LurosCore
import ObjectiveC.runtime
import UIKit

/// Restorable method-swizzle registry for plugin hooks. One active hook per
/// (class, selector); a second hook on the same pair is refused until the first
/// is restored, so rollback is always a single `method_setImplementation` back
/// to the saved IMP. before/after call the original; replace suppresses it and
/// only fires the event (JS cannot return a value synchronously).
@MainActor
final class PluginNativeSwizzle {
    static let shared = PluginNativeSwizzle()

    /// Set by the executor: (pluginID, hookID, argument descriptors).
    var onFire: ((String, String, [JSONValue]) -> Void)?

    struct Entry {
        let pluginID: String
        let hookID: String
        let cls: AnyClass
        let selector: Selector
        let previousIMP: IMP
        let mode: String
    }

    private var entries: [Entry] = []
    private var activeKeys: [String: String] = [:]

    @objc dynamic var pluginIDs: Set<String> { Set(entries.map(\.pluginID)) }

    private init() {}

    private func key(_ cls: AnyClass, _ selector: Selector) -> String {
        "\(NSStringFromClass(cls))#\(NSStringFromSelector(selector))"
    }

    @objc dynamic func hook(pluginID: String, hookID: String, className: String, selectorName: String, mode: String, signature: String) -> String? {
        guard let cls = NSClassFromString(className) else { return "Unknown class \(className)" }
        let selector = NSSelectorFromString(selectorName)
        guard let method = class_getInstanceMethod(cls, selector) else { return "Unknown method \(selectorName)" }
        let pairKey = key(cls, selector)
        if activeKeys[pairKey] != nil { return "Already hooked by another plugin" }
        let previousIMP = method_getImplementation(method)
        let fire: ([JSONValue]) -> Void = { [weak self] args in
            self?.onFire?(pluginID, hookID, args)
        }
        let newIMP: IMP?
        switch (signature, mode) {
        case ("v", "before"):
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, sel: Selector) in
                fire([])
                unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> Void).self)(obj, sel)
            } as @convention(block) (AnyObject, Selector) -> Void)
        case ("v", "after"):
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, sel: Selector) in
                unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> Void).self)(obj, sel)
                fire([])
            } as @convention(block) (AnyObject, Selector) -> Void)
        case ("v", "replace"):
            newIMP = imp_implementationWithBlock({ (_: AnyObject, _: Selector) in fire([]) } as @convention(block) (AnyObject, Selector) -> Void)
        case ("o", "before"):
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, sel: Selector) -> AnyObject? in
                fire([])
                return unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> AnyObject?).self)(obj, sel)
            } as @convention(block) (AnyObject, Selector) -> AnyObject?)
        case ("o", "after"):
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, sel: Selector) -> AnyObject? in
                let result = unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> AnyObject?).self)(obj, sel)
                fire([])
                return result
            } as @convention(block) (AnyObject, Selector) -> AnyObject?)
        case ("o", "replace"):
            newIMP = imp_implementationWithBlock({ (_: AnyObject, _: Selector) -> AnyObject? in fire([]); return nil } as @convention(block) (AnyObject, Selector) -> AnyObject?)
        case ("vo", "before"):
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, sel: Selector, arg: AnyObject?) in
                fire([PluginNativeValues.encode(arg)])
                unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)(obj, sel, arg)
            } as @convention(block) (AnyObject, Selector, AnyObject?) -> Void)
        case ("vo", "after"):
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, sel: Selector, arg: AnyObject?) in
                unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)(obj, sel, arg)
                fire([PluginNativeValues.encode(arg)])
            } as @convention(block) (AnyObject, Selector, AnyObject?) -> Void)
        case ("vo", "replace"):
            newIMP = imp_implementationWithBlock({ (_: AnyObject, _: Selector, arg: AnyObject?) in fire([PluginNativeValues.encode(arg)]) } as @convention(block) (AnyObject, Selector, AnyObject?) -> Void)
        default:
            return "Unsupported signature \(signature); use v, o or vo"
        }
        guard let newIMP else { return "Unable to build trampoline" }
        method_setImplementation(method, newIMP)
        entries.append(Entry(pluginID: pluginID, hookID: hookID, cls: cls, selector: selector, previousIMP: previousIMP, mode: mode))
        activeKeys[pairKey] = hookID
        return nil
    }

    @objc dynamic func unhook(pluginID: String, hookID: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else { return false }
        restore(at: index)
        return true
    }

    @objc dynamic func restore(pluginID: String) {
        for index in entries.indices.reversed() where entries[index].pluginID == pluginID {
            restore(at: index)
        }
    }

    @objc dynamic func restoreAll() {
        for index in entries.indices.reversed() { restore(at: index) }
    }

    private func restore(at index: Int) {
        let entry = entries[index]
        if let method = class_getInstanceMethod(entry.cls, entry.selector) {
            method_setImplementation(method, entry.previousIMP)
        }
        activeKeys[key(entry.cls, entry.selector)] = nil
        entries.remove(at: index)
    }
}