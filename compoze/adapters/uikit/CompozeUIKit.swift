// compoze UIKit adapter — maps the 10-kind compoze node vocabulary onto
// real UIKit views. Same job as compoze_gtk.c (../gtk4/compoze_gtk.c) and
// compoze-dom.mjs (../web/compoze-dom.mjs): app-agnostic, nothing here
// knows what app is on the other side of the handle, one registry of
// node-id -> view. Decode is CompozeCore.swift's job (CompozeHandle,
// CompozeOp); this file only turns decoded ops into view mutations.
//
// NEEDS THE APPLE SDK (`import UIKit`) and so cannot compile on this
// Linux host — it is checked with `swiftc -parse` only (`zig build
// compoze-swift-sample`), same as the ledger's SwiftUI sample. The
// decode layer it is built on (CompozeCore.swift) DOES compile and run
// here, against the real counter app (`zig build compoze-swift-test`) —
// see Verify.swift.
//
// Widget mapping (see README.md next to this file):
//   column/row  -> UIStackView (.vertical/.horizontal, spacing prop)
//   scroll      -> UIScrollView wrapping a vertical UIStackView, pinned
//                  by Auto Layout so content grows down and scrolls
//   section     -> a bordered UIView: title UILabel over a content
//                  UIStackView(vertical, spacing 6) — UIKit has no
//                  GtkFrame/GroupBox, so this is built by hand
//   text        -> UILabel, numberOfLines = 0; style -> font/color
//   button      -> UIButton(configuration: .plain())
//   text_field  -> UITextField
//   toggle      -> UIStackView(horizontal) [UILabel, UISwitch] — UISwitch
//                  carries no label of its own
//   select      -> UIButton with `menu`/`showsMenuAsPrimaryAction`; the
//                  menu's UIAction items are the options
//   option      -> NO view: pure data, routed into the parent select's
//                  menu, exactly like the GTK/DOM adapters route it into
//                  a dropdown model
//
// The one guard this platform does NOT need, unlike GTK: setting a
// UIKit control's value property (`.text =`, `.isOn =`, ...)
// programmatically does not fire its UIControl.Event actions — there is
// no signal-blocking equivalent of compoze_gtk.c's block_handlers/
// unblock_handlers because there is no feedback signal to block. The one
// guard that DOES still apply, because it is about a text cursor rather
// than a feedback loop: a controlled UITextField's value round-trips as
// TEXT_CHANGED -> update -> a `value` set_prop carrying the same string,
// and naively reassigning `.text` moves the caret to the end on every
// keystroke — compare first and skip when equal; on a genuine change,
// restore the selection as sensibly as possible.
import UIKit

public final class CompozeUIKit {
    private final class Node {
        let id: UInt32
        let kind: CompozeNodeKind

        /// The view the PARENT sees (added to the parent's children
        /// container). Nil only for `option` — a data-only node.
        var outer: UIView?
        /// Where CHILDREN of this node are attached — the stack view for
        /// column/row/scroll/section; nil for leaf kinds and option.
        var inner: UIStackView?

        /// The adapter's own ordered child-id vector: `insert_child`'s
        /// index is into the host's list as of that point in the stream,
        /// so this — not `inner.arrangedSubviews` — is the source of
        /// truth for index resolution and for destroy_node's recursion.
        var children: [UInt32] = []
        var parentId: UInt32 = 0

        // toggle: outer is the row stack; these are its two parts.
        var toggleLabel: UILabel?
        var toggleSwitch: UISwitch?

        // section: outer is the whole bordered stack; this is its title.
        var sectionTitle: UILabel?

        // select: outer is a UIButton with a UIMenu; option_id strings
        // never touch UIKit's model, only our own array, translating
        // stable option_id <-> menu-item identity (the wire never
        // carries an index; indexes break on reorder).
        var selectedId: String = ""

        // option (data-only): owned copies of its two props.
        var optLabel: String = ""
        var optId: String = ""

        init(id: UInt32, kind: CompozeNodeKind) {
            self.id = id
            self.kind = kind
        }
    }

    private let handle: CompozeHandle
    /// The view every root node gets pinned into via Auto Layout — the
    /// UIKit analogue of `gtk_window_set_child`. Typically a view
    /// controller's own `view`.
    private let container: UIView
    private var nodes: [UInt32: Node] = [:]
    private var rootId: UInt32 = 0
    private var rootConstraints: [NSLayoutConstraint] = []

    public init(handle: CompozeHandle, container: UIView) {
        self.handle = handle
        self.container = container
        // The usual order is mount-then-attach, so the mount frame is
        // already pending: apply it now so the host never touches ops.
        apply()
    }

    /// Call from a ~50 ms `Timer`/`DispatchSourceTimer` (the GTK shell's
    /// `g_timeout_add(50, ...)`, `LedgerRuntime`'s default interval).
    public func pump() {
        if handle.tick() { apply() }
    }

    public func detach() {
        if rootId != 0 { destroyRecursive(rootId) }
        nodes.removeAll()
    }

    // ---- the drain loop -----------------------------------------------

    private func apply() {
        let ops: [CompozeOp]
        do {
            ops = try handle.drain()
        } catch {
            assertionFailure("compoze_uikit: bad op buffer (\(error))")
            return
        }
        for op in ops { applyOne(op) }
    }

    private func applyOne(_ op: CompozeOp) {
        switch op.opcode {
        case .createNode:
            guard let kind = CompozeNodeKind(rawValue: op.key) else {
                assertionFailure("compoze_uikit: unknown node kind \(op.key) (protocol drift?)")
                return
            }
            createNode(id: op.node, kind: kind)
        case .destroyNode:
            destroyRecursive(op.node)
        case .insertChild:
            insertChild(parentId: op.parent, childId: op.node, index: Int(op.index))
        case .removeChild:
            removeChild(parentId: op.parent, childId: op.node)
        case .moveChild:
            moveChild(parentId: op.parent, childId: op.node, index: Int(op.index))
        case .setPropStr:
            guard let key = CompozePropKey(rawValue: op.key) else { return }
            setPropStr(nodeId: op.node, key: key, value: op.str)
        case .setPropInt, .setPropBool:
            guard let key = CompozePropKey(rawValue: op.key) else { return }
            setPropInt(nodeId: op.node, key: key, value: op.ival)
        case .setRoot:
            setRoot(op.node)
        }
    }

    // ---- op: create_node ------------------------------------------------
    // Defaults matter: a prop at its default is NOT sent on create, so
    // every view below is constructed at the compoze defaults
    // (enabled=true, spacing=6, style=body, checked=false, empty strings).

    private func makeSection() -> (outer: UIView, inner: UIStackView, title: UILabel) {
        let title = UILabel()
        title.font = .preferredFont(forTextStyle: .headline)
        title.numberOfLines = 1
        let content = UIStackView()
        content.axis = .vertical
        content.spacing = 6
        let outer = UIStackView(arrangedSubviews: [title, content])
        outer.axis = .vertical
        outer.spacing = 6
        outer.isLayoutMarginsRelativeArrangement = true
        outer.layoutMargins = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        outer.layer.borderWidth = 1
        outer.layer.borderColor = UIColor.separator.cgColor
        outer.layer.cornerRadius = 6
        return (outer, content, title)
    }

    private func createNode(id: UInt32, kind: CompozeNodeKind) {
        let n = Node(id: id, kind: kind)

        switch kind {
        case .column, .row:
            let stack = UIStackView()
            stack.axis = kind == .column ? .vertical : .horizontal
            stack.spacing = 6
            n.outer = stack
            n.inner = stack

        case .scroll:
            let scroll = UIScrollView()
            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = 6
            scroll.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
                // Pins content width to the viewport so the stack grows
                // only vertically — a horizontal scroller would need this
                // dropped, but compoze's `scroll` kind is vertical-only.
                stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            ])
            n.outer = scroll
            n.inner = stack

        case .section:
            let (outer, inner, title) = makeSection()
            n.outer = outer
            n.inner = inner
            n.sectionTitle = title

        case .text:
            let label = UILabel()
            label.numberOfLines = 0
            applyTextStyle(label, style: 0)
            n.outer = label

        case .button:
            var config = UIButton.Configuration.plain()
            config.title = ""
            let button = UIButton(configuration: config)
            button.addAction(UIAction { [weak self] _ in
                self?.dispatch(node: id, kind: .click)
            }, for: .touchUpInside)
            n.outer = button

        case .textField:
            let field = UITextField()
            field.borderStyle = .roundedRect
            field.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.dispatch(node: id, kind: .textChanged, text: field.text ?? "")
            }, for: .editingChanged)
            field.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.dispatch(node: id, kind: .submit, text: field.text ?? "")
            }, for: .editingDidEndOnExit)
            n.outer = field

        case .toggle:
            let label = UILabel()
            let sw = UISwitch()
            sw.addAction(UIAction { [weak self] _ in
                self?.dispatch(node: id, kind: .toggled, ival: sw.isOn ? 1 : 0)
            }, for: .valueChanged)
            let stack = UIStackView(arrangedSubviews: [label, sw])
            stack.axis = .horizontal
            stack.spacing = 6
            n.outer = stack
            n.toggleLabel = label
            n.toggleSwitch = sw

        case .select:
            var config = UIButton.Configuration.plain()
            config.title = ""
            let button = UIButton(configuration: config)
            button.showsMenuAsPrimaryAction = true
            button.menu = UIMenu(children: [])
            n.outer = button

        case .option:
            break // data-only: no view; routed to the parent select below.
        }

        nodes[id] = n
    }

    // ---- op: insert_child / remove_child --------------------------------

    private func insertChild(parentId: UInt32, childId: UInt32, index: Int) {
        guard let p = nodes[parentId], let c = nodes[childId] else { return }
        p.children.insert(childId, at: min(index, p.children.count))
        c.parentId = parentId

        if p.kind == .select || c.kind == .option {
            rebuildSelect(p)
            return
        }
        guard let inner = p.inner, let view = c.outer else { return }
        inner.insertArrangedSubview(view, at: index)
    }

    /// move_child (abi v2): same-parent reorder; the wire index is against
    /// the child list AFTER the node's own removal, and the view instance
    /// MUST survive — that state preservation is the op's contract.
    private func moveChild(parentId: UInt32, childId: UInt32, index: Int) {
        guard let p = nodes[parentId], let c = nodes[childId] else { return }
        if let i = p.children.firstIndex(of: childId) { p.children.remove(at: i) }
        p.children.insert(childId, at: min(index, p.children.count))

        if p.kind == .select || c.kind == .option {
            rebuildSelect(p) // options carry no view; the menu rebuild IS the move
            return
        }
        guard let inner = p.inner, let view = c.outer else { return }
        // insertArrangedSubview of an ALREADY-arranged subview moves it in
        // place — UIStackView documents this — so first-responder status
        // and UITextField state survive. Do NOT call removeArrangedSubview
        // first: that is exactly the state-losing path this op exists to
        // avoid.
        inner.insertArrangedSubview(view, at: index)
    }

    private func removeChild(parentId: UInt32, childId: UInt32) {
        guard let p = nodes[parentId], let c = nodes[childId] else { return }
        if let i = p.children.firstIndex(of: childId) { p.children.remove(at: i) }
        c.parentId = 0

        if p.kind == .select || c.kind == .option {
            rebuildSelect(p)
            return
        }
        c.outer?.removeFromSuperview()
    }

    // ---- op: destroy_node -------------------------------------------------
    // Recursive over the adapter's own child vector, mirroring
    // compoze_gtk.c's op_destroy_node: the stream guarantees
    // remove-before-destroy, so by the time this runs the subtree is
    // already detached from its parent's view hierarchy.

    private func destroyRecursive(_ id: UInt32) {
        guard let n = nodes[id] else { return }
        for child in n.children { destroyRecursive(child) }
        if rootId == id {
            rootId = 0
            n.outer?.removeFromSuperview()
        }
        nodes.removeValue(forKey: id)
    }

    // ---- op: set_prop -----------------------------------------------------

    private func applyTextStyle(_ label: UILabel, style: Int64) {
        switch style {
        case 1: // heading
            label.font = .preferredFont(forTextStyle: .headline)
            label.textColor = .label
        case 2: // mono
            label.font = .monospacedSystemFont(ofSize: UIFont.labelFontSize, weight: .regular)
            label.textColor = .label
        case 3: // err
            label.font = .preferredFont(forTextStyle: .body)
            label.textColor = .systemRed
        case 4: // muted
            label.font = .preferredFont(forTextStyle: .body)
            label.textColor = .secondaryLabel
        default: // body
            label.font = .preferredFont(forTextStyle: .body)
            label.textColor = .label
        }
    }

    /// Button tone -> a whole UIButton.Configuration swap (UIKit's unit of
    /// button appearance). The title must be re-read first: it lives on
    /// the configuration being replaced.
    private func applyButtonTone(_ button: UIButton, tone: Int64) {
        let title = button.configuration?.title ?? ""
        var config: UIButton.Configuration
        switch tone {
        case 1: // primary
            config = .borderedProminent()
        case 2: // destructive
            config = .tinted()
            config.baseForegroundColor = .systemRed
            config.baseBackgroundColor = .systemRed
        default: // normal
            config = .plain()
        }
        config.title = title
        button.configuration = config
    }

    /// GUARD: compare-and-skip + selection preservation. See the file
    /// header — UIKit's `.text =` does not itself trigger `.editingChanged`
    /// (there is no feedback loop to guard against, unlike GTK's
    /// `gtk_editable_set_text`), but naively reassigning on every
    /// echoed keystroke still moves the caret to the end.
    private func setFieldValue(_ field: UITextField, _ value: String) {
        guard field.text != value else { return }
        let wasFirstResponder = field.isFirstResponder
        let offset = wasFirstResponder ? field.offset(from: field.beginningOfDocument, to: field.selectedTextRange?.start ?? field.endOfDocument) : nil
        field.text = value
        if wasFirstResponder, let offset,
           let pos = field.position(from: field.beginningOfDocument, offset: min(offset, value.utf16.count)) {
            field.selectedTextRange = field.textRange(from: pos, to: pos)
        }
    }

    private func setPropStr(nodeId: UInt32, key: CompozePropKey, value: String) {
        guard let n = nodes[nodeId] else { return }
        switch key {
        case .label:
            switch n.kind {
            case .button, .select:
                var config = (n.outer as? UIButton)?.configuration ?? .plain()
                config.title = value
                (n.outer as? UIButton)?.configuration = config
            case .toggle:
                n.toggleLabel?.text = value
            case .option:
                n.optLabel = value
                if let sel = nodes[n.parentId] { rebuildSelect(sel) }
            default:
                break
            }
        case .value:
            if n.kind == .text {
                (n.outer as? UILabel)?.text = value
            } else if n.kind == .textField, let field = n.outer as? UITextField {
                setFieldValue(field, value)
            }
        case .placeholder:
            (n.outer as? UITextField)?.placeholder = value
        case .title:
            n.sectionTitle?.text = value
        case .selectedId:
            n.selectedId = value
            rebuildSelect(n)
        case .optionId:
            n.optId = value
            if let sel = nodes[n.parentId] { rebuildSelect(sel) }
        default:
            break
        }
    }

    private func setPropInt(nodeId: UInt32, key: CompozePropKey, value: Int64) {
        guard let n = nodes[nodeId] else { return }
        switch key {
        case .checked:
            n.toggleSwitch?.isOn = value != 0
        case .enabled:
            switch n.kind {
            case .button, .select: (n.outer as? UIButton)?.isEnabled = value != 0
            case .textField: (n.outer as? UITextField)?.isEnabled = value != 0
            case .toggle: n.toggleSwitch?.isEnabled = value != 0
            default: break
            }
        case .spacing:
            (n.outer as? UIStackView)?.spacing = CGFloat(value)
        case .keyboard:
            (n.outer as? UITextField)?.keyboardType = value == 1 ? .decimalPad : value == 2 ? .numberPad : .default
        case .style:
            if let label = n.outer as? UILabel { applyTextStyle(label, style: value) }
        case .padding:
            if let stack = n.outer as? UIStackView {
                stack.isLayoutMarginsRelativeArrangement = true
                let inset = CGFloat(value)
                stack.layoutMargins = UIEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
            }
        case .tone:
            if let button = n.outer as? UIButton { applyButtonTone(button, tone: value) }
        default:
            break
        }
    }

    // ---- select/option model routing ------------------------------------
    // Mirrors compoze_gtk.c's rebuild_select: every option-affecting op
    // (insert/remove/label/option_id) rebuilds the parent select's menu
    // from the adapter's own child vector, then re-asserts the desired
    // selected_id.

    private func rebuildSelect(_ sel: Node) {
        guard sel.kind == .select, let button = sel.outer as? UIButton else { return }

        var selectedTitle = "Select…"
        let actions: [UIAction] = sel.children.compactMap { childId in
            guard let opt = nodes[childId], opt.kind == .option else { return nil }
            let isSelected = opt.optId == sel.selectedId && !sel.selectedId.isEmpty
            if isSelected { selectedTitle = opt.optLabel }
            return UIAction(title: opt.optLabel, state: isSelected ? .on : .off) { [weak self] _ in
                self?.dispatch(node: sel.id, kind: .selectionChanged, text: opt.optId)
            }
        }
        button.menu = UIMenu(children: actions)
        var config = button.configuration ?? .plain()
        config.title = selectedTitle
        button.configuration = config
    }

    // ---- op: set_root -----------------------------------------------------

    private func setRoot(_ id: UInt32) {
        guard let n = nodes[id], let view = n.outer else { return }
        NSLayoutConstraint.deactivate(rootConstraints)
        view.removeFromSuperview()
        rootId = id
        container.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        rootConstraints = [
            view.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor),
        ]
        NSLayoutConstraint.activate(rootConstraints)
    }

    // ---- input -> compoze_dispatch_event -----------------------------------

    private func dispatch(node: UInt32, kind: CompozeEventKind, text: String = "", ival: Int64 = 0) {
        if handle.dispatch(node: node, kind: kind, text: text, ival: ival) { apply() }
    }
}
