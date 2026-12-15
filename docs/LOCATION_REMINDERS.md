# Location reminders

A location reminder tells you something when you get to a place. It comes in two
shapes:

- **A place you pick.** A title, an optional note, a place name, its latitude and
  longitude, and a circle around that point (150 m by default).
- **A task.** A title with no coordinates, like "buy milk", plus a kind of shop
  (supermarket, convenience shop, pharmacy, bakery, hardware shop, fuel station,
  butcher, greengrocer, clothes shop, pet shop, florist, bookshop). Nexus finds
  the nearest shops of that kind and rings when you walk into one: **"You need
to buy milk."**

Both can ring once, or every time you arrive.

**Where your data goes.** Places and reminders are stored in Nexus's own settings
file on the phone. The only network call is the shop search for a task: one
request to OpenStreetMap's public Overpass API with no account and no key. It
sends a shop tag and the phone's rough position, and gets back shop names and
positions. A place reminder never touches the network.

## Add one

1. Open **Settings → Place reminders**.
2. Tap **Add reminder**.
3. Choose **Shops near me** or **A place I pick**.
   - For a task: type a title (`Buy milk`), pick the kind of shop, and choose the
     circle size. Nexus keeps the nearest three shops within 2 km.
   - For a place: type a title, a note if you want one, the place name, and the
     latitude and longitude.
4. Turn on **Every arrival** if it should repeat.
5. Tap **Save reminder**.

The first save asks for location permission, because the phone must check your
position with Nexus closed. The app says why first, in one sentence.

You can also just ask the assistant: **"remind me to buy milk"**. It picks the
kind of shop and says which one it picked. If the item is unclear ("buy a
lamp"), it still picks the most likely kind (hardware shop) and tells you.

## What the user must allow

### Android

- **Location → Allow all the time.** "While using the app" is not enough: a
  proximity alert must be able to fire in the background. Nexus asks for the
  foreground permission and then the background one, in that order.
- **Use precise location** should stay on. A coarse fix widens every circle.
- **Battery → Unrestricted** for Nexus. Doze can delay a fence until the phone
  next wakes; setting Nexus to unrestricted (Settings → Apps → Nexus → Battery)
  keeps arrivals prompt. This is the battery setting to mention when a reminder
  arrives late.
- Notifications must be allowed, or the fence fires with nothing on the screen.

Android arms each reminder with `LocationManager.addProximityAlert`, inside the
app's `LocationReminders.kt`. The alert's receiver posts the notification itself
and records the reminder id; Dart collects the id on its next run and marks the
reminder done in the store.

### iOS

- **Location → Always**, with **Precise Location** on.
- **Notifications** allowed for Nexus.
- **Background App Refresh** on (iOS still delivers region events without it,
  but reopening the app after an event is smoother with it).

iOS uses `CLCircularRegion` monitoring (`ios/Runner/LocationReminders.swift`).
The system launches the app in the background to deliver `didEnterRegion`, posts
the notification, and records the id for Dart. iOS allows **20 monitored regions
per app**; beyond that, the extra reminders stay in the list but cannot be armed.

The iPhone does not wake for a region instantly: an arrival can take a minute or
two, and it needs cell or Wi-Fi around the place.

## Shop search and cache

A task is searched around the phone's last known position, in a 2 km circle.
Services are tried in this order, and the first real answer wins:

1. **Overpass**, at four public servers: `maps.mail.ru` first, then
   `overpass.kumi.systems`, `overpass.private.coffee` and `overpass-api.de`.
2. **Nominatim**, `nominatim.openstreetmap.org/search`, when every Overpass
   server fails. It searches by name (`q=supermarket`) inside a box around the
   phone, then drops anything outside the 2 km circle.

Every request sends a plain `User-Agent`, because both services ask for one.
Every answer is parsed as JSON: an HTML error page, a timeout or any status but
200 counts as a failure and moves to the next server. Only when all of them fail
is the answer "no answer".

This matters: on 2026-12-14 a live check near La Plagne (45.518, 6.690) found
`overpass-api.de` refusing clients ("permanently banned"), `kumi` and
`private.coffee` answering with an HTML page, `mail.ru` timing out with a 504,
and Nominatim returning Spar at 45.51381, 6.69763. With the fallback list the
search still returns shops; with a single server it returned nothing.

Up to forty Overpass answers come back; the nearest three are kept and fenced.
The answer is cached on the phone and used again until:

- the phone has moved more than **500 m** from where the search was made, or
- the answer is more than **a day** old.

The search runs when a task is saved, and while Nexus is open (the screen checks
every 20 seconds, the assistant every 15). A failed search changes nothing: the
fences already armed stay armed, and the screen says **"No connection to the
shop map"**. The next try waits five minutes.

One notification per task, even with three fences: all three use the same
notification id, so the second shop cannot stack a second notice.

## Circle and trigger logic

Distance is a haversine great-circle distance in metres (`distanceMeters` in
`lib/core/geo_distance.dart`). A reminder fires when the fix is **inside** any of
its circles and was **outside** on the previous check, and it is not already
done. Standing inside is not a new arrival. A repeat reminder fires again after
you leave and come back; a one-shot reminder is marked done and all its fences
are removed — one for a place, one per shop for a task.

The phone's fence covers the closed-app case. While the **Place reminders**
screen is open, Nexus also checks the current fix every 20 seconds, which covers
one case a fence cannot report: a reminder saved while you are already inside its
circle.

## Limits

- Circle: 50 m to 5 km. A task fences each shop with this circle.
- A place is a name plus coordinates the user supplies. No name lookup ever
  happens for a place reminder.
- A task needs the network for its first shop search. Offline, it is saved and
  unarmed until the search works.
- The phone must be somewhere OpenStreetMap knows: a new estate or a rural road
  may return nothing.

## Tests

`test/location_reminders_test.dart` covers places: the distance (known
distances and symmetry), the entry edge (inside fires once, outside never, the
radius edge, leaving and returning, a done reminder), the stored form, the
fence payload and removal, the permission messages (denied and denied forever),
the assistant gate, and the screen (add, list, delete, a refusal that keeps the
form).

`test/shop_reminders_test.dart` covers tasks: which word picks which kind, the
Overpass query and answer, an HTML page moving to the next server, the
Nominatim fallback and its circle, the nearest three, the 500 m and one-day cache rule,
three fences under one notification, the store, the assistant's task path
(including "buy a lamp" and a failed search), and the screen adding a task.

## Status

The Dart logic, the screen and both native bridges build, and the tests above
pass. The shop search has not been run against the live Overpass service from a
phone, and no arrival has been seen on a phone in this change. The checks that
remain are: one live "remind me to buy milk" with the network up, then one walk
into a found shop on Android and one on the iPhone, with Nexus closed, to see
the notification and the "Done" row.
