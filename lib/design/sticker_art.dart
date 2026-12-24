// Generated from the approved design prototype: every sticker is a silhouette
// (drawn thick and white behind) plus its art, both in a 100x100 box.
part of 'stickers.dart';

enum StickerArt {
  photo(
    'M14 20h72a8 8 0 0 1 8 8v46a8 8 0 0 1-8 8H14a8 8 0 0 1-8-8V28a8 8 0 0 1 8-8z',
    '<rect x="6" y="20" width="88" height="62" rx="8" fill="#6fd0ff"/><circle cx="70" cy="39" r="9" fill="#ffe14d"/><path d="M6 74L33 44l19 22 13-13 29 26a8 8 0 0 1-8 3H14a8 8 0 0 1-8-8z" fill="#17b877"/><path d="M33 44l19 22-9 16H14L6 74z" fill="#0f8f5b"/>',
  ),
  film(
    'M12 40L10 26 82 10l5 14-60 14h63v44a7 7 0 0 1-7 7H19a7 7 0 0 1-7-7z',
    '<path d="M12 40h78v42a7 7 0 0 1-7 7H19a7 7 0 0 1-7-7z" fill="#262331"/><path d="M10 26L82 10l5 14-74 17z" fill="#f4f1fb"/><path d="M24 23l13 11 14-3-13-11zM52 17l13 11 14-3-13-11z" fill="#262331"/><path d="M43 53v23l21-11.500z" fill="#ff5fa8"/>',
  ),
  doc(
    'M24 8h36l20 20v58a6 6 0 0 1-6 6H24a6 6 0 0 1-6-6V14a6 6 0 0 1 6-6z',
    '<path d="M24 8h36l20 20v58a6 6 0 0 1-6 6H24a6 6 0 0 1-6-6V14a6 6 0 0 1 6-6z" fill="#fff7dd"/><path d="M60 8l20 20H60z" fill="#ffb52e"/><path d="M30 42h38M30 54h38M30 66h22" stroke="#c9b98a" stroke-width="5" stroke-linecap="round"/><path d="M55 79c5-9 7 5 11-2 3-4 4 1 7-1" stroke="#5a4bff" stroke-width="4" fill="none" stroke-linecap="round"/>',
  ),
  box(
    'M50 12L88 28V72L50 90L12 72V28z',
    '<path d="M50 48l38-20v44L50 90z" fill="#c9793a"/><path d="M50 48L12 28v44l38 18z" fill="#e09a55"/><path d="M50 12l38 16-38 20-38-20z" fill="#f3b877"/><path d="M31 20l38 20v15l9-4.500V35L40 16z" fill="#ff7a2f"/>',
  ),
  link(
    'M35 28h12v13H36a9 9 0 0 0 0 18h11v13H35a22 22 0 0 1 0-44zM53 28h12a22 22 0 0 1 0 44H53V59h11a9 9 0 0 0 0-18H53zM34 43h32v14H34z',
    '<path d="M35 28h12v13H36a9 9 0 0 0 0 18h11v13H35a22 22 0 0 1 0-44zM53 28h12a22 22 0 0 1 0 44H53V59h11a9 9 0 0 0 0-18H53z" fill="#4a7dff"/><rect x="34" y="43" width="32" height="14" rx="7" fill="#21d4c5"/>',
  ),
  camera(
    'M34 24l6-9h20l6 9h18a8 8 0 0 1 8 8v42a8 8 0 0 1-8 8H16a8 8 0 0 1-8-8V32a8 8 0 0 1 8-8z',
    '<path d="M34 24l6-9h20l6 9h18a8 8 0 0 1 8 8v42a8 8 0 0 1-8 8H16a8 8 0 0 1-8-8V32a8 8 0 0 1 8-8z" fill="#ff5fa8"/><path d="M8 42h84v20H8z" fill="#ffd0e4"/><circle cx="50" cy="52" r="20" fill="#262331"/><circle cx="50" cy="52" r="12" fill="#6fd0ff"/><circle cx="55" cy="47" r="4" fill="#fff"/><circle cx="80" cy="33" r="4" fill="#ffe14d"/>',
  ),
  folder(
    'M12 22h27l9 11h40a6 6 0 0 1 6 6v40a6 6 0 0 1-6 6H12a6 6 0 0 1-6-6V28a6 6 0 0 1 6-6z',
    '<path d="M12 22h27l9 11h40a6 6 0 0 1 6 6v20H6V28a6 6 0 0 1 6-6z" fill="#e8a200"/><path d="M6 47h88v32a6 6 0 0 1-6 6H12a6 6 0 0 1-6-6z" fill="#ffcf33"/><path d="M20 72h22" stroke="#e8a200" stroke-width="6" stroke-linecap="round"/>',
  ),
  lock(
    'M26 44V34a24 24 0 0 1 48 0v10h4a7 7 0 0 1 7 7v33a7 7 0 0 1-7 7H22a7 7 0 0 1-7-7V51a7 7 0 0 1 7-7z',
    '<path d="M32 46V34a18 18 0 0 1 36 0v12" stroke="#a9b4c9" stroke-width="12" fill="none"/><rect x="15" y="44" width="70" height="47" rx="8" fill="#ffc41f"/><path d="M50 58a7 7 0 0 1 4 12.500V79h-8v-8.500A7 7 0 0 1 50 58z" fill="#5b3c00"/>',
  ),
  star(
    'M50 6c5 28 16 39 44 44-28 5-39 16-44 44-5-28-16-39-44-44 28-5 39-16 44-44z',
    '<path d="M50 6c5 28 16 39 44 44-28 5-39 16-44 44-5-28-16-39-44-44 28-5 39-16 44-44z" fill="#2fe6a0"/>',
  ),
  heart(
    'M50 88C10 60 6 40 14 26c9-14 28-12 36 4 8-16 27-18 36-4 8 14 4 34-36 62z',
    '<path d="M50 88C10 60 6 40 14 26c9-14 28-12 36 4 8-16 27-18 36-4 8 14 4 34-36 62z" fill="#ff4d7d"/><path d="M24 32c4-6 10-6 14-3" stroke="#ffc2d3" stroke-width="6" fill="none" stroke-linecap="round"/>',
  ),
  clock(
    'M50 8a42 42 0 1 1 0 84 42 42 0 0 1 0-84z',
    '<circle cx="50" cy="50" r="42" fill="#ff7a2f"/><circle cx="50" cy="50" r="31" fill="#fff7ee"/><path d="M50 32v19l12 9" stroke="#262331" stroke-width="6" fill="none" stroke-linecap="round" stroke-linejoin="round"/>',
  ),
  ghost(
    'M50 8c22 0 34 16 34 36v46l-12-9-11 9-11-9-11 9-11-9-12 9V44C16 24 28 8 50 8z',
    '<path d="M50 8c22 0 34 16 34 36v46l-12-9-11 9-11-9-11 9-11-9-12 9V44C16 24 28 8 50 8z" fill="#cfc6ff"/><ellipse cx="38" cy="42" rx="6" ry="8" fill="#262331"/><ellipse cx="62" cy="42" rx="6" ry="8" fill="#262331"/><ellipse cx="50" cy="60" rx="7" ry="8" fill="#262331"/>',
  ),
  check(
    'M50 8a42 42 0 1 1 0 84 42 42 0 0 1 0-84z',
    '<circle cx="50" cy="50" r="42" fill="#1fc77a"/><path d="M31 52l13 13 26-28" stroke="#fff" stroke-width="10" fill="none" stroke-linecap="round" stroke-linejoin="round"/>',
  ),
  crown(
    'M10 30l22 16 18-30 18 30 22-16-9 52H19z',
    '<path d="M10 30l22 16 18-30 18 30 22-16-9 52H19z" fill="#ffc41f"/><path d="M17 70h66l-2 12H19z" fill="#ff8a1f"/><circle cx="50" cy="58" r="6" fill="#ff4d7d"/>',
  ),
  moon(
    'M62 8a43 43 0 1 0 30 58A36 36 0 0 1 62 8z',
    '<path d="M62 8a43 43 0 1 0 30 58A36 36 0 0 1 62 8z" fill="#ffe37a"/><circle cx="36" cy="46" r="6" fill="#edc94f"/><circle cx="48" cy="70" r="8" fill="#edc94f"/>',
  ),
  flag(
    'M20 8h8v5h56L70 32l14 19H28v41h-8z',
    '<path d="M20 8h8v84h-8z" fill="#a9b4c9"/><path d="M28 13h56L70 32l14 19H28z" fill="#ff5a4d"/>',
  );

  const StickerArt(this.silhouette, this.art);

  final String silhouette;
  final String art;
}

/// Pictures inside a parcel card, 200x200.
const _scenes = {
  ParcelKind.film:
      '<circle cx="100" cy="102" r="42" fill="#ffe9a3"/><g stroke="#fff" stroke-opacity=".28" stroke-width="7"><path d="M42 114h116M54 128h92"/></g><path d="M0 132q25-12 50 0t50 0 50 0 50 0v68H0z" fill="#0d1b3e" fill-opacity=".55"/><path d="M-20 154q25-12 50 0t50 0 50 0 50 0 50 0v46H-20z" fill="#0d1b3e" fill-opacity=".6"/><path d="M160 134c-3-28-2-46 3-62" stroke="#1b1330" stroke-width="5" fill="none"/><path d="M163 72c-16-11-27-7-33 3 13-5 23-4 33-3zm0 0c-9-16-21-18-29-15 13 3 21 8 29 15zm0 0c5-15 17-20 27-15-12 3-19 7-27 15zm0 0c15-6 25-1 29 10-9-7-19-10-29-10z" fill="#1b1330"/>',
  ParcelKind.doc:
      '<g transform="rotate(-6 100 100)"><path d="M52 40h72l28 28v110H52z" fill="#fffdf4"/><path d="M124 40l28 28h-28z" fill="#000" fill-opacity=".2"/><path d="M68 86h64M68 102h68M68 118h52M68 134h62" stroke="#141218" stroke-opacity=".18" stroke-width="6" stroke-linecap="round"/><path d="M92 162c8-20 12 10 20-5 5-10 8 6 16 0" stroke="#3a37e0" stroke-width="5" fill="none" stroke-linecap="round"/></g>',
  ParcelKind.photo:
      '<circle cx="146" cy="58" r="20" fill="#fff3b8"/><path d="M-10 160L62 74l44 54 28-30 80 82v30H-10z" fill="#0b2b3a" fill-opacity=".65"/><path d="M62 74l18 22-12 6-9-7-10 9-8-6z" fill="#fff"/>',
  ParcelKind.many:
      '<g transform="translate(16 34) rotate(-13 40 40) scale(.86)"><path d="M14 20h72a8 8 0 0 1 8 8v46a8 8 0 0 1-8 8H14a8 8 0 0 1-8-8V28a8 8 0 0 1 8-8z" stroke="#fff" stroke-width="9" stroke-linejoin="round"/><rect x="6" y="20" width="88" height="62" rx="8" fill="#6fd0ff"/><circle cx="70" cy="39" r="9" fill="#ffe14d"/><path d="M6 74L33 44l19 22 13-13 29 26a8 8 0 0 1-8 3H14a8 8 0 0 1-8-8z" fill="#17b877"/><path d="M33 44l19 22-9 16H14L6 74z" fill="#0f8f5b"/></g><g transform="translate(102 22) rotate(10 40 40) scale(.82)"><path d="M12 40L10 26 82 10l5 14-60 14h63v44a7 7 0 0 1-7 7H19a7 7 0 0 1-7-7z" stroke="#fff" stroke-width="9" stroke-linejoin="round"/><path d="M12 40h78v42a7 7 0 0 1-7 7H19a7 7 0 0 1-7-7z" fill="#262331"/><path d="M10 26L82 10l5 14-74 17z" fill="#f4f1fb"/><path d="M24 23l13 11 14-3-13-11zM52 17l13 11 14-3-13-11z" fill="#262331"/><path d="M43 53v23l21-11.500z" fill="#ff5fa8"/></g><g transform="translate(58 92) rotate(-3 40 40) scale(.9)"><path d="M24 8h36l20 20v58a6 6 0 0 1-6 6H24a6 6 0 0 1-6-6V14a6 6 0 0 1 6-6z" stroke="#fff" stroke-width="9" stroke-linejoin="round"/><path d="M24 8h36l20 20v58a6 6 0 0 1-6 6H24a6 6 0 0 1-6-6V14a6 6 0 0 1 6-6z" fill="#fff7dd"/><path d="M60 8l20 20H60z" fill="#ffb52e"/><path d="M30 42h38M30 54h38M30 66h22" stroke="#c9b98a" stroke-width="5" stroke-linecap="round"/><path d="M55 79c5-9 7 5 11-2 3-4 4 1 7-1" stroke="#5a4bff" stroke-width="4" fill="none" stroke-linecap="round"/></g>',
};
