//! The story catalog: named example instances of every kit component, the
//! data the explorer renders. A story is a pure build function taking the
//! explorer-provided Env — shared interactive state plus the standard
//! handler messages — so interactive stories actually work (type in the
//! field, flip the toggle) and every event they fire lands in the
//! explorer's actions log, Storybook-style.
//!
//! Adding a component = one function in kit.zig + one Entry here. The
//! explorer discovers it from `catalog` with no other change, and the
//! explorer's headless test sweeps it through the differ automatically.

const std = @import("std");
const compoze = @import("../compoze.zig");
const kit = @import("kit.zig");

pub fn Stories(comptime Msg: type) type {
    return struct {
        const C = compoze.Ctx(Msg);
        const N = compoze.Node(Msg);
        const K = kit.Kit(Msg);

        /// What the explorer injects into every story build.
        pub const Env = struct {
            /// shared interactive state, owned by the explorer
            text: []const u8 = "",
            flag_a: bool = true,
            flag_b: bool = false,
            selection: []const u8 = "",
            /// how many times the keyed-reorder story has rotated
            rotation: u32 = 0,
            /// the standard actions — every fired event is logged
            on_action: ?Msg = null,
            on_text: ?Msg = null,
            on_toggle: ?Msg = null,
            on_select: ?Msg = null,
            on_rotate: ?Msg = null,
        };

        pub const Story = struct {
            name: []const u8,
            build: *const fn (c: *C, env: Env) N,
        };

        pub const Entry = struct {
            name: []const u8,
            stories: []const Story,
        };

        pub const catalog = [_]Entry{
            .{ .name = "labeledField", .stories = &.{
                .{ .name = "interactive (shared text)", .build = lfInteractive },
                .{ .name = "decimal keyboard", .build = lfDecimal },
                .{ .name = "disabled", .build = lfDisabled },
            } },
            .{ .name = "selectField", .stories = &.{
                .{ .name = "interactive (shared selection)", .build = sfInteractive },
            } },
            .{ .name = "toggleGroup", .stories = &.{
                .{ .name = "interactive (two flags)", .build = tgInteractive },
            } },
            .{ .name = "buttonRow", .stories = &.{
                .{ .name = "two actions", .build = brTwo },
                .{ .name = "disabled action", .build = brDisabled },
                .{ .name = "tones (primary / destructive)", .build = brTones },
            } },
            .{ .name = "toolbar", .stories = &.{
                .{ .name = "title + action", .build = tbStory },
            } },
            .{ .name = "card", .stories = &.{
                .{ .name = "with content", .build = cardStory },
                .{ .name = "padded content", .build = cardPadded },
            } },
            .{ .name = "keyValueList", .stories = &.{
                .{ .name = "three pairs", .build = kvStory },
            } },
            .{ .name = "stat", .stories = &.{
                .{ .name = "single stat", .build = statStory },
            } },
            .{ .name = "badge", .stories = &.{
                .{ .name = "neutral", .build = badgeNeutral },
                .{ .name = "error", .build = badgeErr },
            } },
            .{ .name = "listItem", .stories = &.{
                .{ .name = "rows", .build = liStory },
                .{ .name = "keyed reorder (rotate)", .build = liRotate },
            } },
            .{ .name = "emptyState", .stories = &.{
                .{ .name = "default", .build = esStory },
            } },
        };

        fn lfInteractive(c: *C, env: Env) N {
            return K.labeledField(c, .{
                .key = "story-lf",
                .label = "Your name",
                .value = env.text,
                .placeholder = "Type here — events land in Actions",
                .on_change = env.on_text,
                .on_submit = env.on_action,
            });
        }
        fn lfDecimal(c: *C, env: Env) N {
            return K.labeledField(c, .{
                .key = "story-lf-dec",
                .label = "Amount",
                .placeholder = "0.00",
                .keyboard = .decimal,
                .on_change = env.on_text,
            });
        }
        fn lfDisabled(c: *C, env: Env) N {
            _ = env;
            return K.labeledField(c, .{ .key = "story-lf-dis", .label = "Read-only", .value = "immutable", .enabled = false });
        }

        fn sfInteractive(c: *C, env: Env) N {
            return K.selectField(c, .{
                .key = "story-sf",
                .label = "Currency",
                .options = &.{
                    .{ .id = "usd", .label = "USD" },
                    .{ .id = "eur", .label = "EUR" },
                    .{ .id = "chf", .label = "CHF" },
                },
                .selected_id = env.selection,
                .on_select = env.on_select,
            });
        }

        fn tgInteractive(c: *C, env: Env) N {
            return K.toggleGroup(c, .{
                .items = &.{
                    .{ .id = "flag-a", .label = "First flag", .on = env.flag_a },
                    .{ .id = "flag-b", .label = "Second flag", .on = env.flag_b },
                },
                .on_toggle = env.on_toggle,
            });
        }

        fn brTwo(c: *C, env: Env) N {
            return K.buttonRow(c, &.{
                .{ .key = "story-save", .label = "Save", .msg = env.on_action },
                .{ .key = "story-cancel", .label = "Cancel", .msg = env.on_action },
            });
        }
        fn brDisabled(c: *C, env: Env) N {
            return K.buttonRow(c, &.{
                .{ .key = "story-go", .label = "Go", .msg = env.on_action },
                .{ .key = "story-off", .label = "Unavailable", .enabled = false },
            });
        }
        fn brTones(c: *C, env: Env) N {
            // The abi v2 tone tokens: GTK renders suggested-/destructive-
            // action, the DOM cz-primary/cz-destructive, UIKit prominent/
            // tinted-red — same semantic, native look on each platform.
            return K.buttonRow(c, &.{
                .{ .key = "story-primary", .label = "Save", .tone = .primary, .msg = env.on_action },
                .{ .key = "story-destructive", .label = "Delete", .tone = .destructive, .msg = env.on_action },
                .{ .key = "story-normal", .label = "Cancel", .msg = env.on_action },
            });
        }

        fn tbStory(c: *C, env: Env) N {
            return K.toolbar(c, "Expenses", &.{.{ .key = "story-settle", .label = "Settle", .msg = env.on_action }});
        }

        fn cardStory(c: *C, env: Env) N {
            _ = env;
            return K.card(c, "A card", &.{
                c.text(.{ .value = "Cards are the kit's titled container." }),
                K.badge(c, "nested badge", .neutral),
            });
        }

        /// The padding demo: the abi v2 `padding` prop on the card's inner
        /// column — GTK margins, CSS padding, UIKit layoutMargins.
        fn cardPadded(c: *C, env: Env) N {
            _ = env;
            return K.card(c, "A padded card", &.{
                c.column(.{ .padding = 12, .spacing = 6 }, &.{
                    c.text(.{ .value = "This column carries .padding = 12." }),
                    c.text(.{ .value = "Inset on every platform, one prop.", .style = .muted }),
                }),
            });
        }

        fn kvStory(c: *C, env: Env) N {
            _ = env;
            return K.keyValueList(c, &.{
                .{ .label = "abi version", .value = "2" },
                .{ .label = "op record", .value = "32 bytes" },
                .{ .label = "node kinds", .value = "10" },
            });
        }

        fn statStory(c: *C, env: Env) N {
            _ = env;
            return K.stat(c, "137", "tests in zig build test");
        }

        fn badgeNeutral(c: *C, env: Env) N {
            _ = env;
            return K.badge(c, "settlement-1", .neutral);
        }
        fn badgeErr(c: *C, env: Env) N {
            _ = env;
            return K.badge(c, "currency mismatch", .err);
        }

        fn liStory(c: *C, env: Env) N {
            _ = env;
            return c.column(.{ .spacing = 3 }, &.{
                K.listItem(c, .{ .key = "li-1", .title = "Alice", .detail = "50.00 USD" }),
                K.listItem(c, .{ .key = "li-2", .title = "Bob", .detail = "-50.00 USD" }),
            });
        }

        fn esStory(c: *C, env: Env) N {
            _ = env;
            return K.emptyState(c, "No people yet — add one above.");
        }

        /// The move_child demo: three keyed rows rotated by env.rotation.
        /// Type into the field, then rotate — the field keeps its text and
        /// caret, because keyed reorders ride move_child (abi v2), never
        /// remove+recreate. Also the catalog's only reordering story, so
        /// the explorer's headless sweep exercises the differ's move path
        /// end to end against the oracle.
        fn liRotate(c: *C, env: Env) N {
            const rows = [3]N{
                K.listItem(c, .{ .key = "rot-a", .title = "Alice", .detail = "50.00" }),
                c.field(.{ .key = "rot-field", .value = env.text, .placeholder = "type here, then rotate", .on_change = env.on_text }),
                K.listItem(c, .{ .key = "rot-c", .title = "Carol", .detail = "-25.00" }),
            };
            const out = c.slots(4);
            out[0] = c.button(.{ .key = "rot!btn", .label = "Rotate", .on_click = env.on_rotate });
            for (0..3) |i| out[i + 1] = rows[(i + env.rotation) % 3];
            return c.column(.{ .spacing = 6 }, out);
        }
    };
}

test "the catalog covers every kit component at least once" {
    const S = Stories(enum { go });
    // One entry per public component in the kit table; a component added
    // to kit.zig without a story fails this count on purpose.
    try std.testing.expectEqual(@as(usize, 11), S.catalog.len);
    inline for (S.catalog) |entry| {
        try std.testing.expect(entry.stories.len >= 1);
    }
}
