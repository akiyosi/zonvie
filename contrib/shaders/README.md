# Tree-sitter shader samples

Seven post-process shaders that draw from the structure of the code, not from
its pixels: which function holds the cursor, which identifiers are its
parameters, how deep a line is nested, where the syntax is broken, which
cells are a literal.

| Shader | What it shows |
|---|---|
| `ts_spotlight.glsl` | The function under the cursor is framed; other functions step back. The frame beats twice when the cursor enters. |
| `ts_threads.glsl` | Each parameter of the cursor's function gets its own colour: a pill where it is declared, an underline at every use. The argument under the cursor in a call is ringed. |
| `ts_gutter_glyphs.glsl` | Icons in the sign column for functions, classes, loops, branches and exits, drawn by the shader. A hairline rules off each function. |
| `ts_strata.glsl` | Nesting as stacked plates behind the text, warm past four levels. A rail marks the scope holding the cursor. |
| `ts_faultline.glsl` | The page cracks like glass where the syntax is broken: cracks run over the rows around the break, each shard shows its text a little out of place, red light leaks through, and the broken token is printed out of register. A tail of light reaches in from the window edge. Only once you stop typing; the cracks spread in a third of a second. |
| `ts_zoom.glsl` | The innermost scope holding the cursor (an `if`, a loop, a function) is drawn larger, as one unit of the syntax tree. The rows outside it shrink a little to make the room, so nothing leaves the screen. When the cursor moves to another scope the page goes from one arrangement to the next in a quarter of a second. |
| `ts_literals.glsl` | Literals drawn as what they stand for: a Boolean is a switch, a fraction (`0.35`) has a dial in place of its leading zero, a colour string (`"#rrggbb"`) is a paint chip with its code printed on it. A literal is plain text again while it is edited in Insert mode. |

One more sample, `diff_ribbons.glsl`, reads no syntax tree: it draws diff
mode from the `Diff*` highlight groups. It has [its own section](#diff_ribbonsglsl)
below.

## Use

```toml
[shaders]
enabled = true
paths = ["/absolute/path/to/contrib/shaders/ts_spotlight.glsl"]
```

The buffer needs a Tree-sitter parser. Neovim bundles C, Lua, Markdown, Vim
script, Vimdoc and Query; other languages need their parser installed (for
example through nvim-treesitter). A buffer without one is drawn unchanged.

Load one sample at a time. A shader reads a group as "bit i of the cell's
mask", where i counts the names declared across the whole shader chain, so
a sample placed second in `paths` would read the first one's bits. To
combine two, merge their `@zonvie-hl-groups:` lines into one file and
renumber the bit constants at the top.

This applies to the passes of one chain. Chains defined separately with
`zonvie.shader.define` (see the main README) are different: each gets its own
range of the 32 mask bits, sized by its own declaration, and its shaders still
read their groups from bit 0. The Tree-sitter samples declare between 3 and
14 groups each; how many fit at once, as separate chains, depends on which
ones, since all chains share the 32 bits.

Every sample has its tuning constants at the top of the file: amounts,
colours for dark and light themes, durations.

## How it works

1. A shader declares the highlight groups it wants to read:

   ```glsl
   // @zonvie-hl-groups: ZonvieTsFnB0 ZonvieTsFnB1 ZonvieTsFnB2 ZonvieTsFnB3 ZonvieTsFnB4 ZonvieTsFnB5
   // @zonvie-hl-groups: ZonvieTsCursorBuf ZonvieTsFnName
   ```

2. Names starting with `ZonvieTs` are markers. While a loaded shader
   declares one, Zonvie runs its Tree-sitter layer
   (`src/core/shader_ts_layer.lua`) in Neovim. The layer defines the marker
   groups and places them from each buffer's syntax tree. A marker carries
   only a cterm colour, so it changes nothing an RGB UI draws, and no
   colorscheme needs to know about it.

3. The markers say what a cell *is*, never where the cursor is: which
   function and scope it belongs to (as small numbers, a few marker bits
   each), how deep it is nested, whether it is a parameter. They are placed
   once and follow edits, so moving the cursor resends no text.

4. Where the cursor is arrives separately, as three uniforms:

   | Uniform | Value |
   |---|---|
   | `iTsCursorFn` | id of the innermost function holding the cursor, 0 = none |
   | `iTsCursorScope` | id of the innermost multi-line scope holding it, 0 = none |
   | `iTsCursorNested` | ids of up to four functions nested in that function, 6 bits each |

   The shader compares them with the ids on the cell it shades:

   ```glsl
   uint g = zonvieCellGroupsAt(cell);              // bit i = the i-th declared name
   bool here = (g & 63u) == uint(iTsCursorFn + 0.5) // same function id ...
       && (g & 64u) != 0u;                          // ... in the cursor's buffer
   ```

Removing the shader, or declaring no marker, tears the layer down.

## Markers

On the cells of scopes (functions, classes, loops and branches that span
several lines). A scope covers its rows from its first line's indent to the
window's right edge; where scopes nest, a cell belongs to the innermost one.

| Name | Cells |
|---|---|
| `ZonvieTsFnB0` .. `B5` | id of the function the cell is in, a 6-bit number, 0 = none |
| `ZonvieTsScopeB0` .. `B5` | id of the cell's scope, 0 = none |
| `ZonvieTsDepthB0` `B1` `B2` | the cell's nesting depth, 0 to 7 |

Ids are 1 to 63, per buffer. Scopes within 400 rows of each other get
different ids, and a scope keeps its id while the text around it is edited.

On tokens and rows:

| Name | Cells |
|---|---|
| `ZonvieTsFnHead` | a function's first line, from the function rightward |
| `ZonvieTsFnName` | the name in a function definition |
| `ZonvieTsParam` | a parameter name in a function definition |
| `ZonvieTsParamB0` `B1` `B2` | on a parameter's name, where it is declared and where its function's body uses it: its position, 1 to 7 (cycling) |
| `ZonvieTsExit` | a `return`, `break`, `continue`, `throw` or `goto` statement |
| `ZonvieTsError` | an `ERROR` or `MISSING` node (the first line of one spanning several) |
| `ZonvieTsErrorRow` | one blank cell at the window's right edge, on each row that has such a node |
| `ZonvieTsErrorLine` | every cell of such a row, to the window's right edge: a shader that draws around an error over several rows reads it to find the rows worth searching |

On blank sign-column cells of a construct's first row:

| Name | Row |
|---|---|
| `ZonvieTsSignFn` `ZonvieTsSignClass` `ZonvieTsSignLoop` `ZonvieTsSignBranch` | where a multi-line function, class, loop or branch starts |
| `ZonvieTsSignExit` | an exit statement, on a row no construct starts on |

Following the cursor of the current window (a few cells each, apart from
the first):

| Name | Cells |
|---|---|
| `ZonvieTsCursorBuf` | every cell of the buffer the cursor is in: ids are per buffer, so this says which buffer the cursor uniforms speak of |
| `ZonvieTsRef` | the identifier under the cursor, wherever its function names it |
| `ZonvieTsCallCursor` | the argument list holding the cursor |
| `ZonvieTsCallArg` | the argument holding the cursor |

Depth is per cell, not per row: scope k of a row covers the cells from the
column of its first line rightward, so a shader can draw nested blocks.
Blank lines inside a scope carry the same steps.

Raw Tree-sitter captures (`@keyword.return`, `@markup.heading.1`, ...) and
ordinary groups (`Comment`, `DiagnosticUnderlineError`) can be declared in
the same line and need no layer. At most 32 names are read across the
shader chain. `ts_literals` is written with captures alone (`@boolean`,
`@number`, `@string`): it declares no marker, so the layer does not run for
it, and it works in any buffer with Tree-sitter highlighting.

### Several windows

A shader runs once per surface: the main window with all its splits, and
each external window. The cursor's rect is one value handed to all of them,
so in a window that does not hold the cursor it lands on unrelated cells. A
shader that should look the same in every window therefore reads what to
draw from the cells it shades and from the cursor uniforms, and uses the
cursor's rect only to time an animation:

- The cursor uniforms are the same on every surface, and every window
  showing the cursor's buffer carries `ZonvieTsCursorBuf`, split or
  external. A cell in another buffer may carry the same id by chance; the
  marker tells them apart.
- "Some function holds the cursor" is `iTsCursorFn > 0.5`, whatever buffer
  the shaded cell is in: `ts_spotlight` dims the functions of every window
  with it.
- A marker that needs a window's edge is placed there by the layer
  (`ZonvieTsErrorRow`), not searched for along the row: in a split, the
  cells further along a row belong to the next window.

A sample can also be assigned to one window with
`zonvie.shader.use(name, { win = winid })`. The shader then runs in that
window's own coordinates, the cell helpers return that window's cells, the
cursor's rect is relative to the window, and `iCursorVisible` is 0 while the
cursor is in another window.

## Design notes

The samples follow a few rules, taken from a survey of editor features and
of the reading research behind them:

- **Structure before colour.** The syntax colours are already in use.
  These effects use what is left: lightness of the background, enclosure,
  outline, position in the gutter. Where colour carries meaning
  (`ts_threads`), shape carries it too.
- **The text is not touched.** Tints go to the background only: each
  sample recovers how much of a pixel is glyph from the cell's own colours
  and paints under it. Nothing blurs or glows over a letter. Two samples
  touch text on purpose: `ts_spotlight` moves other functions' text toward
  its background by 38% (it keeps 62% of the contrast), and `ts_faultline`
  prints the red and blue of a broken token one point to either side of
  where it belongs and shows the text under each shard up to 1.5 points
  out of place, which leaves it readable and plainly wrong. Its cracks
  fade where they cross a letter.
- **Two samples redraw the text itself.** `ts_zoom` resamples the page:
  the cursor's scope is stretched, the rest shrunk, each row sideways by
  the factor it has upward so its letters keep their shape. A stretched
  row is stretched from its scope's indent rightward; left of the indent
  it keeps the shrunk rows' width, so the number column and a cursor in
  the indent stay in the window, drawn narrow. `ts_literals`
  paints over a literal's cells and draws the thing it stands for; the
  text comes back while the cursor is on it in Insert or Replace mode.
  Neither is a mark on a range, which is what a decoration could do.
- **Not a highlight.** Each sample draws something a highlight group
  cannot: a frame around many rows, an icon, a plate under a block,
  cracks and light that cross rows, glyphs moved by a fraction of a cell.
- **Only the active thing is loud.** Ambient layers (plates, icons, rules)
  stay near the background. The accent colour is spent on the scope the
  cursor is in.
- **Motion marks an arrival, then stops.** Animation starts when the cursor
  enters a new function or scope, never on a move inside it, and ends
  within 0.3 to 1.5 s. `ts_spotlight` keeps a faint breath at rest; set
  `BREATH` to 0 for a still frame. `ts_faultline` waits for the keys to be
  quiet instead of flagging every half-typed line, then spreads its cracks
  for 0.32 s, tears the broken token for 0.55 s and holds still (`EMBER` =
  0 stills its light too).

## Limits

- Constructs are recognised by node type across the common grammars (the
  tables at the top of `shader_ts_layer.lua`). The layer has been run on
  Lua, C and Vim script, the grammars Neovim bundles; the entries for other
  languages are written from their grammars and not yet exercised. A
  grammar that names its nodes differently gets fewer markers until its
  types are added.
- The samples have been run on macOS, on dark and light backgrounds. For
  Windows and Linux they are only known to compile (HLSL, GLSL 3.3).
- Ids are 6 bits. Two scopes more than 400 rows apart can share one, so two
  windows showing distant parts of one buffer can both light a function.
  A function holding more than four nested functions lights the first four
  with it.
- Parameter positions are marked in the function's own body. A use inside
  a nested function is not marked; a local variable that reuses the name
  is.
- The cursor uniforms follow the current window: two windows on one buffer
  show the same spotlight.
- External windows have been run as `nvim_open_win(..., { external = true })`.
  `--extwindows` takes the same surface path but has not been run: it needs
  a Neovim that accepts the `ext_windows` UI option.
- `ts_faultline` cracks the glass up to 4 rows and 10 columns from the
  break. The cracks stop at the sides of the break's window but not at its
  top or bottom: an error on a window's last row cracks its statusline and
  the top of the window below.
- A sample asks "is this row inside the cursor's function" by looking up
  to 16 cells along the row. A window narrower than that beside another one
  can pick up its neighbour's answer.
- A shader that names `iTime` is redrawn every frame. Six of the seven do,
  for their animations; `ts_gutter_glyphs` does not.
- `ts_zoom` moves pixels, so the mouse still addresses the page as Neovim
  laid it out: a click lands where the text was, not where it is drawn.
  Stretched and shrunk text is the frame resampled, a little softer than
  text set at that size. The shader draws the cursor itself
  (`@zonvie-owns-cursor`): a block with its character, a bar or an
  underline as a solid rect. It scales whole rows of the grid, so in a
  split the windows beside the cursor's are zoomed with it.
- `ts_zoom` finds the scope the cursor left from the previous cursor
  position. Several moves in quick succession each start from the last
  resting arrangement, not from where the page was mid-way.
- `ts_literals` reads a literal off its cells' text: a Boolean by its first
  letter (`t` or `f`, either case), a fraction only when written `0.` and
  digits, a colour only as a quoted `#` and six hex digits. The native
  cursor is part of the frame a shader reads, so the cursor's cell is left
  as the frame has it: a block cursor on a literal shows the character
  really in that cell. The comma after a Boolean is drawn beside its
  switch; while the cursor is on the word or on the comma, the comma stays
  in its own cell. While a string is typed and its closing quote is
  not there yet, the parser can lose the lines after it, and their
  literals are plain text for that moment.
- `ts_literals` slides a switch for a Boolean typed a key at a time. A
  word replaced by keys that reach Neovim as one batch (`ciwtrue` sent at
  once) was seen to get no cell age from the core, and its switch is then
  drawn where it ends up.
- On Linux Zonvie's scrollbar is part of the frame a shader reads, so
  `ts_zoom` scales it with the rows it lies over.
- `ts_zoom` and `ts_literals` have been run on Lua, on a light background
  (`tokyonight-day`), `ts_zoom` also with `linespace` set. They are in the
  compile test below and not in the two visual tests.
- Marks follow an edit one redraw after the edit itself: typed text is not
  held back, and a line whose structure just changed shows its old marks
  for that one frame.
- Cost, measured through the core with a real Neovim on a large Lua
  file, Neovim's own `lsp.lua` (key to first flush, release build): scrolling, cursor moves and
  typing stay within 0.1 to 0.6 ms of running no layer with one sample
  declared. Every combination of syntax colour and marker bits on screen is
  an attribute id Neovim defines once; paging through new text with all 32
  names declared defines thousands and costs 3 to 4 ms a page.
- A buffer over 20,000 lines is left alone unless Tree-sitter highlighting
  already keeps its tree.

## diff_ribbons.glsl

For `nvim -d old new`, its two windows side by side. Neovim lines the two
files up by putting rows of dashes where the other file has more lines. This
sample does not draw those rows: each window shows only its own lines, and a
ribbon between the windows joins each change to its other side, fanning out
from a single line where one side has nothing (Meld calls this a link map).
A change has a thin line along its top and bottom, through the ribbon and
both windows. Unchanged lines are drawn fainter.

```toml
[shaders]
enabled = true
paths = ["/absolute/path/to/contrib/shaders/diff_ribbons.glsl"]
```

It needs no Tree-sitter parser and no layer: it declares `DiffAdd`,
`DiffChange`, `DiffDelete`, `DiffText`, `DiffTextAdd` and `WinSeparator`.
The colours are the colorscheme's. A ribbon and a border line are made from
the background `DiffAdd` or `DiffChange` gives the row, so the look follows
`:highlight DiffAdd guibg=...`.

Tuning, at the top of the file:

| Constant | Effect |
|---|---|
| `STYLE` | 1 ribbons; 0 keeps the rows of the two windows lined up, with the rows of dashes as blank blocks |
| `FADE` | how far an unchanged line fades into the background, 0 = not at all |
| `SMALL` | an unchanged line's size, 1 = full size |
| `ANCHOR` | where a page shorter than its window sits: 0 at the top, 0.5 in the middle |
| `ACCENT`, `ACCENT_DROP`, `LINE`, `RIBBON` | strength of the border lines and of the ribbons |

Limits:

- Two windows side by side, the right one reaching the last column, on an
  opaque window background. The last row of the grid is taken to be the
  command line. At most 62 rows are laid out.
- Leaving the rows of dashes out makes a page shorter than its window by
  that many rows; the rest of the window is blank.
- The ribbons take the divider's column and the right window's sign and
  fold columns: signs there are hidden.
- It moves pixels, so the mouse still addresses the page as Neovim laid it
  out, and the text cursor is drawn where the frame has it.
- A line scrolling out of a window is no longer in the grid; the sample
  reads what it is from the frame's colours. A row of dashes with under
  about 40% of its height left in view can be taken for a change for a
  frame.
- Scrolling the window without the cursor with the mouse moves it alone
  ('scrollbind' follows only the current window). The two pages then no
  longer correspond and no ribbons are drawn until they do.
- Run on macOS on light backgrounds (`tokyonight-day`, the light style of
  `winteriscoming.nvim`) with smooth scrolling from the keyboard and from
  synthetic trackpad gestures, not from a real trackpad with momentum; one
  still on a dark background. For Windows and Linux it is only known to
  compile. GPU time on a 2424 x 1380 window: about 7 ms a frame, 2 ms
  without a shader (every pixel lays the page out).

## Checking

```bash
zig build e2e -Dtest-filter=shader_ts_layer              # markers reach the cell masks, real Neovim (Lua, C)
zig build test -Dtest-filter="sample shaders"            # the samples compile to MSL, HLSL and GLSL 3.3
zig build gui-test -Dtest-filter=visual_ts_shader_samples # the samples draw in the real app
zig build gui-test -Dtest-filter=visual_ts_shader_windows # ... in splits and external windows
```

`visual_ts_shader_samples` shows each sample a Lua and a C buffer on a dark
and a light background and compares every view against the same view
without markers. `visual_ts_shader_windows` does the same for a vertical
split of two buffers and for two external windows beside the main one, and
checks that no window draws from its neighbour's rows. Both write their
captures under `tmp/`.
