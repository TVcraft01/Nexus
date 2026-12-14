// Kinds of shop a task reminder can wait for.
//
// A task like "buy milk" has no place. Nexus works out which kind of shop sells
// that, finds those shops near the phone with OpenStreetMap's Overpass API, and
// fences the nearest few. The mapping is here, in one table, so the assistant,
// the screen and the tests all name a shop kind the same way.
//
// The tags are OpenStreetMap's own (`shop=supermarket`,
// `amenity=pharmacy`). One kind may list more than one tag: a supermarket and a
// grocery both sell milk, and a hardware shop may be tagged either way.

/// One kind of shop, with the OpenStreetMap tags that find it and the words
/// that pick it.
class ShopKind {
  const ShopKind({
    required this.id,
    required this.label,
    required this.filters,
    required this.words,
    this.query = '',
  });

  /// Stored in the reminder and in the tool call. Never shown.
  final String id;

  /// Shown in the list, the form and the assistant's answer.
  final String label;

  /// Overpass tag filters, e.g. `["shop"="supermarket"]`.
  final List<String> filters;

  /// Words that mean this kind of shop. A word matches on a whole-word
  /// boundary, so "paint" does not fire on "painting".
  final List<String> words;

  /// What to ask Nominatim when every Overpass server refuses. Empty means
  /// the label in lower case, which is the plain name people search for.
  final String query;
}

/// The kinds, in the order the picker shows them: everyday food first.
const List<ShopKind> kShopKinds = [
  ShopKind(
    id: 'supermarket',
    label: 'Supermarket',
    query: 'supermarket',
    filters: ['["shop"="supermarket"]', '["shop"="grocery"]'],
    words: [
      'groceries',
      'grocery',
      'milk',
      'eggs',
      'butter',
      'cheese',
      'shopping',
    ],
  ),
  ShopKind(
    id: 'convenience',
    label: 'Convenience shop',
    query: 'convenience store',
    filters: ['["shop"="convenience"]'],
    words: [
      'snack',
      'snacks',
      'drink',
      'drinks',
      'water',
      'chocolate',
      'cigarettes',
      'newspaper',
    ],
  ),
  ShopKind(
    id: 'pharmacy',
    label: 'Pharmacy',
    filters: ['["amenity"="pharmacy"]'],
    words: [
      'medicine',
      'medicines',
      'prescription',
      'pills',
      'tablets',
      'chemist',
      'pharmacy',
    ],
  ),
  ShopKind(
    id: 'bakery',
    label: 'Bakery',
    filters: ['["shop"="bakery"]'],
    words: [
      'bakery',
      'bread',
      'cake',
      'pastry',
      'croissant',
      'baguette',
      'doughnut',
    ],
  ),
  ShopKind(
    id: 'hardware',
    label: 'Hardware shop',
    query: 'hardware store',
    filters: ['["shop"="hardware"]', '["shop"="doityourself"]'],
    words: [
      'hardware',
      'lamp',
      'bulb',
      'screws',
      'screw',
      'nails',
      'nail',
      'paint',
      'hammer',
      'drill',
      'tools',
      'tool',
      'glue',
      'fuse',
      'diy',
    ],
  ),
  ShopKind(
    id: 'fuel',
    label: 'Fuel station',
    query: 'petrol station',
    filters: ['["amenity"="fuel"]'],
    words: ['petrol', 'diesel', 'fuel', 'gas'],
  ),
  ShopKind(
    id: 'butcher',
    label: 'Butcher',
    filters: ['["shop"="butcher"]'],
    words: ['meat', 'chicken', 'steak', 'sausages', 'butcher'],
  ),
  ShopKind(
    id: 'greengrocer',
    label: 'Greengrocer',
    filters: ['["shop"="greengrocer"]'],
    words: [
      'vegetables',
      'veg',
      'fruit',
      'apples',
      'bananas',
      'potatoes',
      'greengrocer',
    ],
  ),
  ShopKind(
    id: 'clothes',
    label: 'Clothes shop',
    filters: ['["shop"="clothes"]'],
    words: ['shirt', 'shoes', 'socks', 'trousers', 'jacket', 'clothes'],
  ),
  ShopKind(
    id: 'pet',
    label: 'Pet shop',
    query: 'pet shop',
    filters: ['["shop"="pet"]'],
    words: ['dog food', 'cat food', 'pet food', 'pet', 'litter'],
  ),
  ShopKind(
    id: 'florist',
    label: 'Florist',
    filters: ['["shop"="florist"]'],
    words: ['flower', 'flowers', 'bouquet', 'florist'],
  ),
  ShopKind(
    id: 'books',
    label: 'Bookshop',
    filters: ['["shop"="books"]'],
    words: ['book', 'books'],
  ),
];

/// The shop kind with this [id], or null for an id this build does not know.
ShopKind? shopKindById(String? id) {
  if (id == null) return null;
  for (final kind in kShopKinds) {
    if (kind.id == id) return kind;
  }
  return null;
}

/// The kind a task most likely needs, and the word that decided it.
class ShopKindSuggestion {
  const ShopKindSuggestion(this.kind, this.word);

  final ShopKind kind;

  /// The word in the task that chose [kind]. Null when nothing matched and
  /// the everyday default was used, which is the one case the assistant has
  /// to say out loud.
  final String? word;

  bool get wasGuessed => word == null;
}

/// Picks the shop kind for a task like "buy milk".
///
/// The first kind with a matching whole word wins, in table order. A task that
/// matches nothing is a supermarket: it is the kind that covers the most
/// everyday items, and it is safer than refusing to remind at all.
ShopKindSuggestion shopKindForTask(String title) {
  final text = title.toLowerCase();
  for (final kind in kShopKinds) {
    for (final word in kind.words) {
      final match = RegExp('(?<![a-z])${RegExp.escape(word)}(?![a-z])')
          .hasMatch(text);
      if (match) return ShopKindSuggestion(kind, word);
    }
  }
  return ShopKindSuggestion(kShopKinds.first, null);
}
