import 'package:xml/xml.dart';

/// Piccole scorciatoie per navigare un XmlElement per nome locale (cioè
/// ignorando il prefisso del namespace, es. "w:p" -> "p"): usate dai lettori
/// DOCX/XLSX scritti a mano in questo progetto.
extension XmlElementNav on XmlElement {
  /// Il primo figlio diretto con questo nome locale, o null.
  XmlElement? childNamed(String local) {
    for (final e in childElements) {
      if (e.name.local == local) return e;
    }
    return null;
  }

  /// Tutti i figli diretti con questo nome locale.
  Iterable<XmlElement> childrenNamed(String local) =>
      childElements.where((e) => e.name.local == local);

  /// Il valore di un attributo per nome locale (es. "val"), o null.
  String? attrVal(String local) {
    for (final a in attributes) {
      if (a.name.local == local) return a.value;
    }
    return null;
  }

  /// Il primo discendente (a qualunque profondità) con questo nome locale.
  /// Serve per i blocchi `<w:drawing>`, dove l'elemento che ci interessa
  /// (es. `<a:blip>`) è annidato sotto diversi livelli non sempre uguali.
  XmlElement? findDescendant(String local) {
    for (final n in descendants) {
      if (n is XmlElement && n.name.local == local) return n;
    }
    return null;
  }
}
