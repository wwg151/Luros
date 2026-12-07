// Chat Toolbar — customizable chat title-bar controls.
// Uses native `ctx.ui.navbar` for crisp UIBarButtonItem layout & reliable taps,
// and universal `ctx.native` (NSInvocation + controllers + menuItems) to push
// Settings / any Settings sub-page, trigger any "More (…)" menu UIAction,
// open URLs, or invoke arbitrary ObjC controllers/selectors.

var STORAGE_KEY = 'chatToolbar.config.v1';
var ctx = null;

var SETTINGS_CLASS_MAP = {
    root: 'SettingsViewController',
    preferences: 'ChatPreferencesController',
    desktopPet: 'DesktopPetController',
    modelProviders: 'ModelProvidersController',
    defaultModels: 'DefaultModelsController',
    permissionMode: 'PermissionModeController',
    promptInjection: 'PromptInjectionController',
    memories: 'MemoriesController',
    skills: 'SkillsController',
    plugins: 'PluginsController',
    toolchain: 'ToolchainController',
    sdks: 'SDKListController',
    developmentTools: 'DevelopmentToolController',
    apps: 'AppsController',
    templates: 'TemplatesController',
    storage: 'StorageController',
    weChat: 'ChannelController',
    git: 'GitSettingsController',
    about: 'AboutViewController'
};

var MORE_MENU_KEYWORDS = {
    newChat: ['new conversation', '新建对话', '新对话'],
    rename: ['rename conversation', '重命名'],
    compact: ['compact context', '压缩上下文', '压缩'],
    git: ['open git', 'git'],
    terminal: ['open terminal', '终端', 'terminal'],
    files: ['browse files', '浏览文件', '文件'],
    team: ['team', '团队'],
    distribute: ['distribute', '分发', '打包'],
    delete: ['delete conversation', '删除对话', '删除']
};

// Map common symbols to PluginSafeSymbol-supported names so native navbar icons
// always render cleanly.
var SAFE_SYMBOL_MAP = {
    'folder': 'doc.text',
    'pencil': 'wand.and.stars',
    'square.and.pencil': 'wand.and.stars',
    'square.and.arrow.up': 'arrow.clockwise',
    'person.3': 'sparkles',
    'pawprint': 'star',
    'brain': 'sparkles',
    'shippingbox': 'hammer',
    'wrench.and.screwdriver': 'hammer',
    'app.badge': 'puzzlepiece.extension',
    'doc.on.doc': 'doc.text',
    'internaldrive': 'memorychip',
    'arrow.triangle.branch': 'link',
    'message': 'bell',
    'text.quote': 'doc.text',
    'sidebar.left': 'slider.horizontal.3',
    'paperplane': 'bolt',
    'ellipsis.circle': 'slider.horizontal.3'
};

var DEFAULT_CONFIG = {
    maxVisible: 3,
    hideNativeMore: false,
    items: [
        { id: 'settings', title: '设置', symbol: 'gearshape', kind: 'settings', target: 'root' },
        { id: 'terminal', title: '终端', symbol: 'terminal', kind: 'moreMenu', target: 'terminal' }
    ]
};

var state = {
    granted: false,
    registeredNavIDs: [],
    overflowBackdropHandle: null,
    overflowSubIDs: []
};

function clone(obj) {
    return JSON.parse(JSON.stringify(obj));
}

function safeSymbol(name) {
    var key = String(name || 'sparkles').trim();
    return SAFE_SYMBOL_MAP[key] || key;
}

function loadConfig() {
    try {
        var raw = ctx.storage.get(STORAGE_KEY);
        if (!raw || typeof raw !== 'object') return clone(DEFAULT_CONFIG);
        var maxVisible = Number(raw.maxVisible);
        if (!isFinite(maxVisible) || maxVisible < 0) maxVisible = 3;
        if (maxVisible > 3) maxVisible = 3;
        var items = Array.isArray(raw.items) ? raw.items.filter(function(it) {
            return it && typeof it === 'object' && it.kind;
        }) : clone(DEFAULT_CONFIG.items);
        return {
            maxVisible: Math.floor(maxVisible),
            hideNativeMore: Boolean(raw.hideNativeMore),
            items: items
        };
    } catch (e) {
        return clone(DEFAULT_CONFIG);
    }
}

function saveConfig(cfg) {
    var clean = {
        maxVisible: Math.max(0, Math.min(3, Math.floor(Number(cfg.maxVisible || 0)))),
        hideNativeMore: Boolean(cfg.hideNativeMore),
        items: Array.isArray(cfg.items) ? cfg.items.map(function(it, idx) {
            return {
                id: String(it.id || ('item-' + idx + '-' + Date.now())),
                title: String(it.title || '快捷入口'),
                symbol: String(it.symbol || 'sparkles'),
                kind: String(it.kind || 'settings'),
                target: it.target !== undefined && it.target !== null ? String(it.target) : '',
                prompt: it.prompt ? String(it.prompt) : undefined,
                url: it.url ? String(it.url) : undefined,
                className: it.className ? String(it.className) : undefined,
                selector: it.selector ? String(it.selector) : undefined,
                args: Array.isArray(it.args) ? it.args : undefined,
                push: it.push ? true : undefined
            };
        }) : []
    };
    ctx.storage.set(STORAGE_KEY, clean);
    return clean;
}

function walkControllers(nodes, predicate) {
    if (!Array.isArray(nodes)) return null;
    for (var i = 0; i < nodes.length; i++) {
        var node = nodes[i];
        if (!node) continue;
        if (predicate(node)) return node;
        if (node.presented) {
            var p = walkControllers([node.presented], predicate);
            if (p) return p;
        }
        if (node.children) {
            var c = walkControllers(node.children, predicate);
            if (c) return c;
        }
    }
    return null;
}

async function findController(suffix) {
    var res = await ctx.native.controllers({ depth: 16 });
    var needle = suffix.toLowerCase();
    return walkControllers(res && res.controllers, function(node) {
        var cls = String(node.class || '').toLowerCase();
        return cls === needle || cls.endsWith('.' + needle);
    });
}

async function findNativeMoreHandle(chat) {
    if (!chat || !chat.navigationItemHandle) return null;
    var res = await ctx.native.invoke({
        handle: chat.navigationItemHandle,
        selector: 'rightBarButtonItems'
    });
    if (res && Array.isArray(res.handles) && res.handles.length > 0) {
        return res.handles[0];
    }
    var single = await ctx.native.invoke({
        handle: chat.navigationItemHandle,
        selector: 'rightBarButtonItem'
    });
    return (single && single.handle) || null;
}

async function dismissOverflowMenu() {
    var subs = state.overflowSubIDs.slice();
    state.overflowSubIDs = [];
    for (var i = 0; i < subs.length; i++) {
        try { await ctx.native.unsubscribe(subs[i]); } catch (e) {}
    }
    if (state.overflowBackdropHandle) {
        var h = state.overflowBackdropHandle;
        state.overflowBackdropHandle = null;
        try { await ctx.native.remove(h, true); } catch (e) {}
    }
}

async function showOverflowMenu(overflowItems) {
    await dismissOverflowMenu();
    var chat = await findController('ChatController');
    if (!chat || !chat.viewHandle) return;

    var tree = await ctx.native.tree({ depth: 1 });
    var rootWin = (tree && tree.windows && tree.windows[0]) || null;
    var hostHandle = (rootWin && rootWin.handle) || chat.viewHandle;
    var winBounds = (rootWin && rootWin.bounds) || { x: 0, y: 0, w: 390, h: 844 };

    var backdrop = await ctx.native.create({ class: 'UIView', interactive: true });
    state.overflowBackdropHandle = backdrop.handle;
    await ctx.native.set(backdrop.handle, 'frame', winBounds, 'rect');
    await ctx.native.set(backdrop.handle, 'backgroundColor', { r: 0, g: 0, b: 0, a: 0.14 }, 'color');
    await ctx.native.add(hostHandle, backdrop.handle);

    var dismissSub = await ctx.native.subscribe({ handle: backdrop.handle, event: 'tap' }, function() {
        dismissOverflowMenu();
    });
    state.overflowSubIDs.push(dismissSub);

    var rowHeight = 44;
    var cardWidth = 216;
    var cardHeight = Math.max(1, overflowItems.length) * rowHeight + 12;
    var cardX = Math.max(12, winBounds.w - cardWidth - 14);
    var cardY = 98;

    var card = await ctx.native.create({ class: 'UIView', interactive: true });
    await ctx.native.set(card.handle, 'frame', { x: cardX, y: cardY, w: cardWidth, h: cardHeight }, 'rect');
    await ctx.native.set(card.handle, 'backgroundColor', 'secondarySystemBackground', 'color');
    await ctx.native.set(card.handle, 'layer.cornerRadius', 14);
    await ctx.native.set(card.handle, 'layer.masksToBounds', false);
    await ctx.native.set(card.handle, 'layer.shadowOpacity', 0.2);
    await ctx.native.set(card.handle, 'layer.shadowRadius', 16);
    await ctx.native.set(card.handle, 'layer.shadowOffset', { x: 0, y: 6 }, 'size');
    await ctx.native.add(backdrop.handle, card.handle);

    for (var i = 0; i < overflowItems.length; i++) {
        var item = overflowItems[i];
        var y = 6 + i * rowHeight;
        var rowView = await ctx.native.create({ class: 'UIView', interactive: true });
        await ctx.native.set(rowView.handle, 'frame', { x: 8, y: y, w: cardWidth - 16, h: rowHeight }, 'rect');
        await ctx.native.add(card.handle, rowView.handle);

        var label = await ctx.native.create({ class: 'UILabel', interactive: false });
        await ctx.native.set(label.handle, 'frame', { x: 12, y: 0, w: cardWidth - 40, h: rowHeight }, 'rect');
        await ctx.native.set(label.handle, 'text', item.title || item.target || '入口');
        await ctx.native.set(label.handle, 'textColor', 'label', 'color');
        await ctx.native.add(rowView.handle, label.handle);

        var sub = await ctx.native.subscribe({ handle: rowView.handle, event: 'tap' }, (function(targetItem) {
            return function() {
                dismissOverflowMenu().then(function() {
                    return executeItem(targetItem);
                }).catch(function(err) {
                    ctx.log.error('overflow action error: ' + String(err));
                });
            };
        })(item));
        state.overflowSubIDs.push(sub);
    }
}

function applyToolbar() {
    var oldIDs = state.registeredNavIDs.slice();
    state.registeredNavIDs = [];
    for (var i = 0; i < oldIDs.length; i++) {
        try { ctx.ui.navbar.removeItem(oldIDs[i]); } catch (e) {}
    }

    var cfg = loadConfig();
    var hasOverflow = cfg.items.length > cfg.maxVisible;
    // PluginGlobalUIEngine caps right navbar items at 3; reserve 1 slot for overflow if needed.
    var directLimit = hasOverflow ? Math.min(cfg.maxVisible, 2) : Math.min(cfg.maxVisible, 3);
    var visible = cfg.items.slice(0, directLimit);
    var overflow = cfg.items.slice(directLimit);

    var order = 10;
    if (overflow.length > 0) {
        var overflowID = 'toolbar-overflow';
        ctx.ui.navbar.setItem({
            id: overflowID,
            screen: 'ChatController',
            position: 'right',
            kind: 'icon',
            symbol: 'slider.horizontal.3',
            title: '更多快捷入口',
            order: order++,
            onTap: function() {
                showOverflowMenu(overflow).catch(function(err) {
                    ctx.log.error('chat-toolbar overflow failed: ' + String(err));
                });
                return {};
            }
        });
        state.registeredNavIDs.push(overflowID);
    }

    // Reverse so visual left-to-right order matches the configured list.
    for (var k = visible.length - 1; k >= 0; k--) {
        var item = visible[k];
        var navID = 'toolbar-' + item.id;
        ctx.ui.navbar.setItem({
            id: navID,
            screen: 'ChatController',
            position: 'right',
            kind: 'icon',
            symbol: safeSymbol(item.symbol),
            title: item.title || '快捷入口',
            order: order++,
            onTap: (function(targetItem) {
                return function() {
                    ctx.log.info('chat-toolbar: tapped ' + (targetItem.title || targetItem.target));
                    executeItem(targetItem).catch(function(err) {
                        var msg = err && err.message ? String(err.message) : String(err);
                        ctx.log.error('chat-toolbar action failed: ' + msg);
                        ctx.ui.present.toast('标题栏动作失败', msg);
                    });
                    return {};
                };
            })(item)
        });
        state.registeredNavIDs.push(navID);
    }
}

async function ensureGrant() {
    if (state.granted) return true;
    state.granted = await ctx.native.requestGrant();
    return state.granted;
}

async function executeItem(item) {
    if (!item || !item.kind) return;

    if (item.kind === 'chatAction' && item.target === 'openToolbarConfig') {
        ctx.ui.present.panel();
        return;
    }
    if (item.kind === 'chatAction' && item.target === 'sendPrompt') {
        var prompt = String(item.prompt || '').trim();
        if (!prompt) throw new Error('未填写 Prompt 内容');
        ctx.service.triggerAgent({ prompt: prompt });
        return;
    }

    if (!(await ensureGrant())) {
        throw new Error('请先在「设置 ▸ 插件」授予 Native 权限');
    }

    if (item.kind === 'settings') {
        var clsName = SETTINGS_CLASS_MAP[item.target] || item.className || 'SettingsViewController';
        var chat = await findController('ChatController');
        if (!chat || !chat.navigationControllerHandle) {
            throw new Error('未找到聊天导航控制器');
        }
        var vc = await ctx.native.create({ class: clsName });
        await ctx.native.invoke({
            handle: chat.navigationControllerHandle,
            selector: 'pushViewController:animated:',
            args: [{ $handle: vc.handle }, true]
        });
        return;
    }

    if (item.kind === 'moreMenu') {
        var chatForMenu = await findController('ChatController');
        var moreHandle = await findNativeMoreHandle(chatForMenu);
        if (!moreHandle) {
            throw new Error('未找到原生更多菜单按钮');
        }
        var menuRes = await ctx.native.menuItems(moreHandle);
        var actions = (menuRes && Array.isArray(menuRes.items)) ? menuRes.items : [];
        var keywords = MORE_MENU_KEYWORDS[item.target] || [String(item.target || '').toLowerCase()];
        var matched = null;
        for (var i = 0; i < actions.length; i++) {
            var a = actions[i];
            var titleLower = String(a.title || '').toLowerCase();
            var idLower = String(a.identifier || '').toLowerCase();
            for (var j = 0; j < keywords.length; j++) {
                var kw = String(keywords[j]).toLowerCase();
                if (kw && (titleLower.indexOf(kw) !== -1 || idLower.indexOf(kw) !== -1)) {
                    matched = a;
                    break;
                }
            }
            if (matched) break;
        }
        if (!matched) {
            throw new Error('当前对话的「更多」菜单中没有找到匹配项：' + (item.title || item.target));
        }
        if (matched.disabled) {
            ctx.ui.present.toast(matched.title, '当前状态下该操作不可用');
            return;
        }
        await ctx.native.invoke({
            handle: matched.handle,
            selector: 'performWithSender:target:',
            args: [null, null]
        });
        return;
    }

    if (item.kind === 'chatAction') {
        if (item.target === 'modelSheet') {
            var chatVC = await findController('ChatController');
            if (!chatVC) throw new Error('未找到 ChatController');
            await ctx.native.invoke({ handle: chatVC.handle, selector: 'presentModelSheet' });
            return;
        }
        if (item.target === 'toggleSidebar') {
            var rootVC = await findController('RootInterfaceController');
            if (!rootVC) throw new Error('未找到 RootInterfaceController');
            await ctx.native.invoke({ handle: rootVC.handle, selector: 'toggleSidebar' });
            return;
        }
        throw new Error('未知聊天动作: ' + item.target);
    }

    if (item.kind === 'url') {
        var urlStr = String(item.url || item.target || '').trim();
        if (!urlStr) throw new Error('未填写 URL');
        var app = await ctx.native.invoke({ class: 'UIApplication', selector: 'sharedApplication' });
        await ctx.native.invoke({
            handle: app.handle,
            selector: 'openURL:options:completionHandler:',
            args: [urlStr, {}, null],
            argHints: ['url', null, null]
        });
        return;
    }

    if (item.kind === 'native') {
        var targetClass = String(item.className || item.target || '').trim();
        if (!targetClass) throw new Error('未填写目标类名');
        if (item.push || !item.selector) {
            var hostChat = await findController('ChatController');
            if (!hostChat || !hostChat.navigationControllerHandle) {
                throw new Error('未找到导航控制器');
            }
            var page = await ctx.native.create({ class: targetClass });
            await ctx.native.invoke({
                handle: hostChat.navigationControllerHandle,
                selector: 'pushViewController:animated:',
                args: [{ $handle: page.handle }, true]
            });
            return;
        }
        var matchedVC = await findController(targetClass);
        if (matchedVC) {
            await ctx.native.invoke({
                handle: matchedVC.handle,
                selector: String(item.selector),
                args: Array.isArray(item.args) ? item.args : []
            });
        } else {
            await ctx.native.invoke({
                class: targetClass,
                selector: String(item.selector),
                args: Array.isArray(item.args) ? item.args : []
            });
        }
    }
}

module.exports = {
    activate: function(pluginCtx) {
        ctx = pluginCtx;

        ctx.ui.commands.register({
            name: 'toolbar',
            description: '打开聊天标题栏自定义控件配置面板',
            handler: function() {
                ctx.ui.present.panel();
                return { message: '已打开标题栏配置面板' };
            }
        });

        ctx.ui.onMessage(async function(method, payload) {
            if (method === 'getConfig') {
                return { config: loadConfig(), granted: state.granted };
            }
            if (method === 'saveConfig') {
                var saved = saveConfig(payload || {});
                applyToolbar();
                return { ok: true, config: saved };
            }
            if (method === 'resetDefault') {
                var reset = saveConfig(DEFAULT_CONFIG);
                applyToolbar();
                return { ok: true, config: reset };
            }
            if (method === 'runItem') {
                await executeItem(payload);
                return { ok: true };
            }
            if (method === 'listMoreMenu') {
                if (!(await ensureGrant())) return { items: [] };
                var chat = await findController('ChatController');
                var h = await findNativeMoreHandle(chat);
                if (!h) return { items: [] };
                return await ctx.native.menuItems(h);
            }
            return { error: 'Unknown method: ' + method };
        });

        applyToolbar();
        ensureGrant().catch(function(err) {
            ctx.log.warn('chat-toolbar grant request: ' + String(err));
        });
    },
    deactivate: function() {
        if (ctx) {
            var oldIDs = state.registeredNavIDs.slice();
            state.registeredNavIDs = [];
            for (var i = 0; i < oldIDs.length; i++) {
                try { ctx.ui.navbar.removeItem(oldIDs[i]); } catch (e) {}
            }
            dismissOverflowMenu().catch(function() {});
        }
    }
};
