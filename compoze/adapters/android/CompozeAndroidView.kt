// compoze Android adapter — maps the 10-kind compoze node vocabulary onto
// real Android views. Same job as compoze_gtk.c (../gtk4/compoze_gtk.c)
// and CompozeUIKit.swift (../uikit/CompozeUIKit.swift): app-agnostic,
// nothing here knows what app is on the other side of dev.zmp.compoze.
// CompozeCore. One registry of node-id -> View.
//
// A SKETCH, NOT A VERIFIED FILE. There is no `kotlinc` on this repo's
// Linux host — unlike CompozeUIKit.swift, which `swiftc -parse` at least
// syntax-checks (`zig build compoze-swift-sample`), NO compiler anywhere
// in this repo has looked at this file. It is written to the same
// standard as the other adapters (mirroring their registry/guard shape,
// reusing the real, host-verified dev.zmp.compoze.CompozeCore decode
// layer — see ../android/README.md), but treat every line as unbuilt
// until an Android Studio project actually compiles it.
//
// Widget mapping (see README.md next to this file):
//   column/row  -> LinearLayout (VERTICAL/HORIZONTAL, spacing via a
//                  dividerDrawable-free manual approach: each child after
//                  the first gets a top/start margin equal to `spacing`)
//   scroll      -> ScrollView wrapping a vertical LinearLayout
//   section     -> a bordered LinearLayout: a bold TextView title over a
//                  vertical LinearLayout(spacing 6) — Android has no
//                  GroupBox either, same hand-built shape as UIKit's
//   text        -> TextView
//   button      -> Button (MaterialButton would need the Material
//                  Components library; plain Button needs nothing extra)
//   text_field  -> EditText
//   toggle      -> a horizontal LinearLayout [TextView, Switch]
//   select      -> a Button showing a PopupMenu of the options (same
//                  reasoning as UIKit's UIMenu button: no cross-version-
//                  safe native "labeled dropdown with stable ids" widget)
//   option      -> NO view: pure data, routed into the parent select's
//                  PopupMenu, exactly like every other adapter routes it
//
// The guard this platform does NOT need, unlike GTK (see
// ../uikit/README.md's identical note for UIKit): setting a View's value
// property programmatically (`editText.setText(...)`, `switch.isChecked
// = ...`) does not itself fire the corresponding listener — there is no
// feedback loop to guard against. The guard that DOES still apply: a
// controlled EditText's value round-trips as TEXT_CHANGED -> update -> a
// `value` set_prop carrying the same string, and naively reassigning
// `.setText` on every echoed keystroke moves the cursor to the end —
// compare first and skip when equal; on a genuine change, restore the
// selection.

package dev.zmp.compoze

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.text.Editable
import android.text.TextWatcher
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.*
import androidx.core.widget.addTextChangedListener

class CompozeAndroidView(
    private val context: Context,
    private val core: CompozeCore,
    private val container: ViewGroup,
) {
    private class Node(val id: Int, val kind: CompozeCore.NodeKind) {
        /** The view the PARENT sees. Null only for `option`. */
        var outer: View? = null
        /** Where CHILDREN attach — the LinearLayout for
         * column/row/scroll/section; null for leaf kinds and option. */
        var inner: LinearLayout? = null

        /** The adapter's own ordered child-id vector: `insert_child`'s
         * index is into the host's list as of that point in the stream,
         * so this — not `inner.childCount` — is the source of truth. */
        val children = mutableListOf<Int>()
        var parentId: Int = 0

        // toggle
        var toggleLabel: TextView? = null
        var toggleSwitch: Switch? = null

        // section
        var sectionTitle: TextView? = null

        // select: outer is a Button; the PopupMenu is rebuilt on demand
        // rather than kept alive, since it's only shown transiently.
        var selectedId: String = ""

        // option (data-only)
        var optLabel: String = ""
        var optId: String = ""
    }

    private val nodes = HashMap<Int, Node>()
    private var rootId: Int = 0
    private val dp: Float = context.resources.displayMetrics.density

    private fun px(dpVal: Int): Int = (dpVal * dp).toInt()

    init {
        // Usual order: mount, THEN construct the adapter, so the pending
        // mount frame is applied here rather than left for the host to
        // touch directly (same as CompozeUIKit.init / compoze_gtk_attach).
        apply()
    }

    /** Call from a ~50 ms Handler.postDelayed loop, started/stopped with
     * the hosting Activity/Fragment's lifecycle (a repeating Handler
     * posted while stopped wastes battery for nothing — same reasoning
     * as LedgerRuntime's scenePhase handling on iOS). */
    fun pump() {
        if (core.tick()) apply()
    }

    fun detach() {
        if (rootId != 0) destroyRecursive(rootId)
        nodes.clear()
    }

    // ---- the drain loop -------------------------------------------------

    private fun apply() {
        for (op in core.drain()) applyOne(op)
    }

    private fun applyOne(op: CompozeCore.Op) {
        when (op.opcode) {
            CompozeCore.Opcode.CREATE_NODE -> {
                val kind = CompozeCore.NodeKind.fromWire(op.key) ?: return
                createNode(op.node, kind)
            }
            CompozeCore.Opcode.DESTROY_NODE -> destroyRecursive(op.node)
            CompozeCore.Opcode.INSERT_CHILD -> insertChild(op.parent, op.node, op.index)
            CompozeCore.Opcode.REMOVE_CHILD -> removeChild(op.parent, op.node)
            CompozeCore.Opcode.MOVE_CHILD -> moveChild(op.parent, op.node, op.index)
            CompozeCore.Opcode.SET_PROP_STR -> {
                val key = CompozeCore.PropKey.fromWire(op.key) ?: return
                setPropStr(op.node, key, op.str)
            }
            CompozeCore.Opcode.SET_PROP_INT, CompozeCore.Opcode.SET_PROP_BOOL -> {
                val key = CompozeCore.PropKey.fromWire(op.key) ?: return
                setPropInt(op.node, key, op.ival)
            }
            CompozeCore.Opcode.SET_ROOT -> setRoot(op.node)
        }
    }

    // ---- op: create_node --------------------------------------------------
    // Defaults matter: a prop at its default is NOT sent on create, so
    // every view below is constructed at the compoze defaults
    // (enabled=true, spacing=6, style=body, checked=false, empty strings).

    private fun makeSection(): Triple<LinearLayout, LinearLayout, TextView> {
        val title = TextView(context).apply { setTypeface(typeface, Typeface.BOLD) }
        val contentBox = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setSpacing(this, 6)
        }
        val outer = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(px(6), px(6), px(6), px(6))
            // Android has no border-drawable shorthand at this level;
            // a real app supplies a shape drawable here. Left unstyled
            // deliberately rather than reaching for a resource this repo
            // (host-verified Java/JNI only) has no build step to package.
            addView(title)
            addView(contentBox)
        }
        return Triple(outer, contentBox, title)
    }

    /** Emulates `spacing` via per-child margins — LinearLayout has no
     * built-in gap property before API 24's `dividerDrawable` trick, and
     * even that needs a drawable resource this repo can't package. */
    private fun setSpacing(box: LinearLayout, dpVal: Int) {
        box.setTag(SPACING_TAG, dpVal)
        for (i in 1 until box.childCount) applyChildMargin(box, box.getChildAt(i), dpVal)
    }

    private fun applyChildMargin(box: LinearLayout, child: View, dpVal: Int) {
        val lp = child.layoutParams as? LinearLayout.LayoutParams ?: return
        if (box.orientation == LinearLayout.VERTICAL) lp.topMargin = px(dpVal) else lp.marginStart = px(dpVal)
        child.layoutParams = lp
    }

    private fun createNode(id: Int, kind: CompozeCore.NodeKind) {
        val n = Node(id, kind)
        when (kind) {
            CompozeCore.NodeKind.COLUMN, CompozeCore.NodeKind.ROW -> {
                val box = LinearLayout(context)
                box.orientation = if (kind == CompozeCore.NodeKind.COLUMN) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
                box.setTag(SPACING_TAG, 6)
                n.outer = box
                n.inner = box
            }
            CompozeCore.NodeKind.SCROLL -> {
                val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL; setTag(SPACING_TAG, 6) }
                val scroll = ScrollView(context).apply { addView(box) }
                n.outer = scroll
                n.inner = box
            }
            CompozeCore.NodeKind.SECTION -> {
                val (outer, inner, title) = makeSection()
                n.outer = outer
                n.inner = inner
                n.sectionTitle = title
            }
            CompozeCore.NodeKind.TEXT -> {
                val label = TextView(context)
                applyTextStyle(label, 0)
                n.outer = label
            }
            CompozeCore.NodeKind.BUTTON -> {
                val button = Button(context)
                button.setOnClickListener { dispatch(id, CompozeCore.EventKind.CLICK) }
                n.outer = button
            }
            CompozeCore.NodeKind.TEXT_FIELD -> {
                val field = EditText(context)
                field.addTextChangedListener(object : TextWatcher {
                    override fun afterTextChanged(s: Editable?) {
                        dispatch(id, CompozeCore.EventKind.TEXT_CHANGED, s?.toString() ?: "")
                    }
                    override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
                    override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
                })
                field.setOnEditorActionListener { _, _, _ ->
                    dispatch(id, CompozeCore.EventKind.SUBMIT, field.text.toString())
                    false
                }
                n.outer = field
            }
            CompozeCore.NodeKind.TOGGLE -> {
                val label = TextView(context)
                val sw = Switch(context)
                sw.setOnCheckedChangeListener { _, checked ->
                    dispatch(id, CompozeCore.EventKind.TOGGLED, "", if (checked) 1L else 0L)
                }
                val row = LinearLayout(context).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    addView(label)
                    addView(sw)
                }
                n.outer = row
                n.toggleLabel = label
                n.toggleSwitch = sw
            }
            CompozeCore.NodeKind.SELECT -> {
                val button = Button(context)
                button.setOnClickListener { showSelectMenu(n) }
                n.outer = button
            }
            CompozeCore.NodeKind.OPTION -> {
                // data-only: no view; routed into the parent select below.
            }
        }
        nodes[id] = n
    }

    // ---- op: insert_child / remove_child -----------------------------------

    private fun insertChild(parentId: Int, childId: Int, index: Int) {
        val p = nodes[parentId] ?: return
        val c = nodes[childId] ?: return
        p.children.add(index.coerceAtMost(p.children.size), childId)
        c.parentId = parentId

        if (p.kind == CompozeCore.NodeKind.SELECT || c.kind == CompozeCore.NodeKind.OPTION) {
            return // options carry no view; the select's menu is built on demand (showSelectMenu)
        }
        val inner = p.inner ?: return
        val view = c.outer ?: return
        inner.addView(view, index)
        val spacing = inner.getTag(SPACING_TAG) as? Int ?: 6
        for (i in 1 until inner.childCount) applyChildMargin(inner, inner.getChildAt(i), spacing)
    }

    private fun removeChild(parentId: Int, childId: Int) {
        val p = nodes[parentId] ?: return
        val c = nodes[childId] ?: return
        p.children.remove(childId)
        c.parentId = 0

        if (p.kind == CompozeCore.NodeKind.SELECT || c.kind == CompozeCore.NodeKind.OPTION) return
        c.outer?.let { p.inner?.removeView(it) }
    }

    /** move_child (abi v2): same-parent reorder; the wire index is against
     * the child list AFTER the node's own removal, and the View instance
     * must survive. LinearLayout has no move API, so remove+addView on the
     * SAME instance: EditText text and scroll positions are preserved;
     * focus may drop across the unparent (documented in the README). */
    private fun moveChild(parentId: Int, childId: Int, index: Int) {
        val p = nodes[parentId] ?: return
        val c = nodes[childId] ?: return
        p.children.remove(childId)
        p.children.add(index.coerceAtMost(p.children.size), childId)

        if (p.kind == CompozeCore.NodeKind.SELECT || c.kind == CompozeCore.NodeKind.OPTION) {
            refreshSelectTitle(p) // options carry no view; nothing else to move
            return
        }
        val inner = p.inner ?: return
        val view = c.outer ?: return
        inner.removeView(view)
        inner.addView(view, index)
    }

    // ---- op: destroy_node ---------------------------------------------------
    // Recursive over the adapter's own child vector, mirroring
    // compoze_gtk.c's op_destroy_node: the stream guarantees
    // remove-before-destroy, so the subtree is already detached.

    private fun destroyRecursive(id: Int) {
        val n = nodes.remove(id) ?: return
        for (child in n.children) destroyRecursive(child)
        if (rootId == id) {
            rootId = 0
            n.outer?.let { container.removeView(it) }
        }
    }

    // ---- op: set_prop -----------------------------------------------------

    private fun applyTextStyle(label: TextView, style: Long) {
        when (style) {
            1L -> { label.setTypeface(Typeface.DEFAULT_BOLD); label.setTextColor(defaultTextColor(label)) } // heading
            2L -> { label.setTypeface(Typeface.MONOSPACE); label.setTextColor(defaultTextColor(label)) } // mono
            3L -> { label.setTypeface(Typeface.DEFAULT); label.setTextColor(Color.RED) } // err
            4L -> { label.setTypeface(Typeface.DEFAULT); label.setTextColor(Color.GRAY) } // muted
            else -> { label.setTypeface(Typeface.DEFAULT); label.setTextColor(defaultTextColor(label)) } // body
        }
    }

    /** Button tone — sketch-level like the rest of this file: a real app
     * would restyle via MaterialButton/theme attributes; plain Button gets
     * a text-color/typeface approximation of primary/destructive. */
    private fun applyButtonTone(button: Button, tone: Long) {
        when (tone) {
            1L -> { button.setTypeface(Typeface.DEFAULT_BOLD); button.setTextColor(Color.rgb(0x25, 0x63, 0xEB)) } // primary
            2L -> { button.setTypeface(Typeface.DEFAULT_BOLD); button.setTextColor(Color.RED) } // destructive
            else -> { button.setTypeface(Typeface.DEFAULT); button.setTextColor(defaultTextColor(button)) } // normal
        }
    }

    private fun defaultTextColor(label: TextView): Int = Color.BLACK // a real app reads this from the current theme

    /** GUARD: compare-and-skip + cursor preservation — same reasoning as
     * CompozeUIKit.swift's setFieldValue. Android EditText.setText does
     * not itself fire the TextWatcher registered above with a matching
     * echo (no feedback loop to guard against), but naively reassigning
     * on every echoed keystroke still moves the cursor to the end. */
    private fun setFieldValue(field: EditText, value: String) {
        if (field.text.toString() == value) return
        val cursor = field.selectionStart
        field.setText(value)
        field.setSelection(cursor.coerceIn(0, value.length))
    }

    private fun setPropStr(nodeId: Int, key: CompozeCore.PropKey, value: String) {
        val n = nodes[nodeId] ?: return
        when (key) {
            CompozeCore.PropKey.LABEL -> when (n.kind) {
                CompozeCore.NodeKind.BUTTON, CompozeCore.NodeKind.SELECT -> (n.outer as? Button)?.text = value
                CompozeCore.NodeKind.TOGGLE -> n.toggleLabel?.text = value
                CompozeCore.NodeKind.OPTION -> {
                    n.optLabel = value
                    nodes[n.parentId]?.let { refreshSelectTitle(it) }
                }
                else -> {}
            }
            CompozeCore.PropKey.VALUE -> when (n.kind) {
                CompozeCore.NodeKind.TEXT -> (n.outer as? TextView)?.text = value
                CompozeCore.NodeKind.TEXT_FIELD -> (n.outer as? EditText)?.let { setFieldValue(it, value) }
                else -> {}
            }
            CompozeCore.PropKey.PLACEHOLDER -> (n.outer as? EditText)?.hint = value
            CompozeCore.PropKey.TITLE -> n.sectionTitle?.text = value
            CompozeCore.PropKey.SELECTED_ID -> {
                n.selectedId = value
                refreshSelectTitle(n)
            }
            CompozeCore.PropKey.OPTION_ID -> {
                n.optId = value
                nodes[n.parentId]?.let { refreshSelectTitle(it) }
            }
            else -> {}
        }
    }

    private fun setPropInt(nodeId: Int, key: CompozeCore.PropKey, value: Long) {
        val n = nodes[nodeId] ?: return
        when (key) {
            CompozeCore.PropKey.CHECKED -> n.toggleSwitch?.isChecked = value != 0L
            CompozeCore.PropKey.ENABLED -> when (n.kind) {
                CompozeCore.NodeKind.BUTTON, CompozeCore.NodeKind.SELECT, CompozeCore.NodeKind.TEXT_FIELD -> n.outer?.isEnabled = value != 0L
                CompozeCore.NodeKind.TOGGLE -> n.toggleSwitch?.isEnabled = value != 0L
                else -> {}
            }
            CompozeCore.PropKey.SPACING -> (n.outer as? LinearLayout)?.let { setSpacing(it, value.toInt()) }
            CompozeCore.PropKey.KEYBOARD -> (n.outer as? EditText)?.inputType = when (value) {
                1L -> android.text.InputType.TYPE_CLASS_NUMBER or android.text.InputType.TYPE_NUMBER_FLAG_DECIMAL
                2L -> android.text.InputType.TYPE_CLASS_NUMBER
                else -> android.text.InputType.TYPE_CLASS_TEXT
            }
            CompozeCore.PropKey.STYLE -> (n.outer as? TextView)?.let { applyTextStyle(it, value) }
            CompozeCore.PropKey.PADDING -> n.outer?.setPadding(px(value.toInt()), px(value.toInt()), px(value.toInt()), px(value.toInt()))
            CompozeCore.PropKey.TONE -> (n.outer as? Button)?.let { applyButtonTone(it, value) }
            else -> {}
        }
    }

    // ---- select/option model routing --------------------------------------
    // Mirrors compoze_gtk.c's rebuild_select and CompozeUIKit.swift's
    // rebuildSelect: option nodes carry no view, only data, and every
    // option-affecting op re-derives the select's presentation from the
    // adapter's own child vector — never from transient PopupMenu state,
    // which (unlike GtkStringList/UIMenu) isn't kept around between taps
    // at all here.

    private fun refreshSelectTitle(sel: Node) {
        if (sel.kind != CompozeCore.NodeKind.SELECT) return
        val button = sel.outer as? Button ?: return
        val selected = sel.children.mapNotNull { nodes[it] }.firstOrNull { it.optId == sel.selectedId && sel.selectedId.isNotEmpty() }
        button.text = selected?.optLabel ?: "Select…"
    }

    private fun showSelectMenu(sel: Node) {
        val button = sel.outer as? Button ?: return
        val menu = PopupMenu(context, button)
        for (childId in sel.children) {
            val opt = nodes[childId] ?: continue
            if (opt.kind != CompozeCore.NodeKind.OPTION) continue
            menu.menu.add(opt.optLabel).setOnMenuItemClickListener {
                dispatch(sel.id, CompozeCore.EventKind.SELECTION_CHANGED, opt.optId)
                true
            }
        }
        menu.show()
    }

    // ---- op: set_root -------------------------------------------------------

    private fun setRoot(id: Int) {
        val n = nodes[id] ?: return
        val view = n.outer ?: return
        container.removeAllViews()
        rootId = id
        container.addView(view, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    // ---- input -> compoze_dispatch_event -------------------------------------

    private fun dispatch(node: Int, kind: CompozeCore.EventKind, text: String = "", ival: Long = 0) {
        if (core.dispatch(node, kind, text, ival)) apply()
    }

    companion object {
        private const val SPACING_TAG = 0x636F7A65 // 'coze', an app-private tag id
    }
}
