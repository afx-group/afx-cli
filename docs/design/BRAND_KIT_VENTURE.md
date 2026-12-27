# Brand kit: afx-cli

> Started 2026-12-26 from `afx-template:docs/design/BRAND_KIT_TEMPLATE.md`; values read from `origin/main` f8ba469. Facts not found in the repo are marked TODO; nothing here is invented.
> Type and sizing rules: hub rule R107 (`artifacts/afx-website/docs/rules/CORE.md`). Rendered floor: R95.
> No earlier brand kit file was found outside this one.

Status: draft · Owner: approval pending · Figma library: TODO (owner)

## 1. Brand essence

- Name: afx-cli
- Positioning line: TODO (owner)
- Three adjectives, "we are not" line, audience: TODO (owner)

## 2. Voice and tone

- Voice line: TODO (owner)
- Demo data is always labelled; no claim is shown as live until it is (portfolio rule).

## 3. Colour

No theme tokens found. Colours, light and dark: TODO (owner)

## 4. Typography

No font declaration found in the main web stylesheet. Families: TODO (owner)

- Official family choice and licence per font: TODO (owner)
- Type scale (R107): caption 12, label 14, body and input 16, title 20, headline 32, display 48 on web; native uses the platform text styles or the generated kit scale.
- Allowed sizes: web 12/14/16/18/20/24/30/32/36/48/60/72/96/128; native also 13/15/17/22/28/34. Dynamic Type and Android font scaling work to 200%.

## 5. Logo and marks

No logo or icon files found.

- Master logo file, clear space, minimum size, one-colour and reversed versions: TODO (owner)

## 6. Imagery and illustration

- TODO (owner)
- Screenshots show the real product; demo data carries the DEMO badge.

## 7. Motion and sound

- Honour reduced motion. Durations and easings come from the shared tokens (`afx-brand-system/tokens.json`).

## 8. Spacing, sizing, layout and components

- Radius: follow the stylesheet tokens.
- Spacing on the 4 px step (4, 8, 12, 16, 24, 32, 40, 48, 64); page gutter 16 on phones; targets 44 pt (48 dp Android).
- Full-height screens use `dvh`/`svh`; no fixed height around text; no horizontal scroll at 360, 390, 768, 1280.
- Shared kits present: none found.
- UI component folders: none found.

## 9. Platform notes

No UI source found in this repo (no TSX, Swift or Kotlin).

## 10. Accessibility

- WCAG AA in light and dark (4.5:1 text, 3:1 large); visible focus; colour is never the only signal.
- Contrast table per brand pair: TODO (owner)

## 11. Assets checklist

- Favicon set, Open Graph image, store screenshots, Play feature graphic, press kit, email header: TODO (owner)

## Type and sizing audit (2026-12-26)

`afx-type-lint.mjs --report --ref origin/main` at f8ba469: **0** off-rule line item(s) in 0 file(s) (none). Existing items are report-only; new ones fail the landing.
