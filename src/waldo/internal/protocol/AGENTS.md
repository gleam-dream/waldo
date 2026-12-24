<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Protocol

Overview: Pure RFB: client message encoders, incremental server message parsing, rectangle decoders (Raw, CopyRect, RRE, Hextile, Zlib, ZRLE) and the framebuffer.

Interface:

- Encode client messages.
- Parse a server message or rectangle from the bytes so far, or answer that more are needed.
- Decode a rectangle into pixels; write, copy and read framebuffer areas.

Invariants:

- A parser consumes nothing until its whole item is present.
- A rectangle outside the framebuffer is clipped, never grown into.
- The framebuffer knows which pixels have not been painted since it was last asked to expect all of them.
- A ZRLE run past its tile, a ZRLE index outside the palette and a copy from outside the screen end the connection. An RRE or Hextile subrectangle is cut at the edge of its rectangle or tile.

Side effects: None

Verification: Unit tests per message and encoding, including truncation.

Source: [docs/design/design.typ#unit-protocol](../../../../docs/design/design.typ#unit-protocol)

Full unit: `nix run .#design-gate-context -- docs/design --unit protocol`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
