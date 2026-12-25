/// The upper half of the single-byte character sets Windows programs wrote
/// before Unicode, and still name in RTF files.
///
/// Each string holds what the bytes 0x80 to 0xFF stand for, in order.
const Map<int, String> _codePages = {
  // Central European: Polish, Czech, Hungarian, Romanian.
  1250:
      '€\u0081‚\u0083„…†‡\u0088‰Š‹ŚŤŽŹ\u0090‘’“”•–—\u0098™š›śťžź'
      '\u00A0ˇ˘Ł¤Ą¦§¨©Ş«¬\u00AD®Ż°±˛ł´µ¶·¸ąş»Ľ˝ľż'
      'ŔÁÂĂÄĹĆÇČÉĘËĚÍÎĎĐŃŇÓÔŐÖ×ŘŮÚŰÜÝŢß'
      'ŕáâăäĺćçčéęëěíîďđńňóôőö÷řůúűüýţ˙',
  // Cyrillic.
  1251:
      'ЂЃ‚ѓ„…†‡€‰Љ‹ЊЌЋЏђ‘’“”•–—\u0098™љ›њќћџ'
      '\u00A0ЎўЈ¤Ґ¦§Ё©Є«¬\u00AD®Ї°±Ііґµ¶·ё№є»јЅѕї'
      'АБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ'
      'абвгдежзийклмнопрстуфхцчшщъыьэюя',
  // Western European.
  1252:
      '€\u0081‚ƒ„…†‡ˆ‰Š‹Œ\u008DŽ\u008F\u0090‘’“”•–—˜™š›œ\u009DžŸ'
      '\u00A0¡¢£¤¥¦§¨©ª«¬\u00AD®¯°±²³´µ¶·¸¹º»¼½¾¿'
      'ÀÁÂÃÄÅÆÇÈÉÊËÌÍÎÏÐÑÒÓÔÕÖ×ØÙÚÛÜÝÞß'
      'àáâãäåæçèéêëìíîïðñòóôõö÷øùúûüýþÿ',
  // Greek.
  1253:
      '€\u0081‚ƒ„…†‡\u0088‰\u008A‹\u008C\u008D\u008E\u008F\u0090‘’“”•–—\u0098™\u009A›\u009C\u009D\u009E\u009F'
      '\u00A0΅Ά£¤¥¦§¨©\uFFFD«¬\u00AD®―°±²³΄µ¶·ΈΉΊ»Ό½ΎΏ'
      'ΐΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡ\uFFFDΣΤΥΦΧΨΩΪΫάέήί'
      'ΰαβγδεζηθικλμνξοπρςστυφχψωϊϋόύώ\uFFFD',
  // Turkish.
  1254:
      '€\u0081‚ƒ„…†‡ˆ‰Š‹Œ\u008D\u008E\u008F\u0090‘’“”•–—˜™š›œ\u009D\u009EŸ'
      '\u00A0¡¢£¤¥¦§¨©ª«¬\u00AD®¯°±²³´µ¶·¸¹º»¼½¾¿'
      'ÀÁÂÃÄÅÆÇÈÉÊËÌÍÎÏĞÑÒÓÔÕÖ×ØÙÚÛÜİŞß'
      'àáâãäåæçèéêëìíîïğñòóôõö÷øùúûüışÿ',
  // Baltic.
  1257:
      '€\u0081‚\u0083„…†‡\u0088‰\u008A‹\u008C¨ˇ¸\u0090‘’“”•–—\u0098™\u009A›\u009C¯˛\u009F'
      '\u00A0\uFFFD¢£¤\uFFFD¦§Ø©Ŗ«¬\u00AD®Æ°±²³´µ¶·ø¹ŗ»¼½¾æ'
      'ĄĮĀĆÄÅĘĒČÉŹĖĢĶĪĻŠŃŅÓŌÕÖ×ŲŁŚŪÜŻŽß'
      'ąįāćäåęēčéźėģķīļšńņóōõö÷ųłśūüżž˙',
};

/// The character [byte] stands for in Windows code page [codePage]. One not
/// known here is read as Western European.
int fromCodePage(int byte, int codePage) => byte < 0x80 || byte > 0xFF
    ? byte
    : (_codePages[codePage] ?? _codePages[1252]!).codeUnitAt(byte - 0x80);

/// The code page a Windows font character set is written in, or null for
/// "whatever the document says".
int? codePageOfCharset(int charset) => switch (charset) {
  0 => 1252,
  161 => 1253,
  162 => 1254,
  186 => 1257,
  204 => 1251,
  238 => 1250,
  _ => null,
};
