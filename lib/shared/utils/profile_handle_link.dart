final _handle = RegExp(r'^@(\w+)$');

/// The username in a profile link, `/@name`. Null for any other path, one that
/// goes on after the name included; a trailing slash is allowed. The website
/// used `/u/name` before, and still redirects it: both must keep opening.
String? usernameFromHandleLink(Uri uri) {
  final segments = uri.pathSegments;
  if (segments.isEmpty || segments.skip(1).any((s) => s.isNotEmpty)) {
    return null;
  }
  return _handle.firstMatch(segments.first)?.group(1);
}

/// The link to share for a profile: `/@name` when it has a username, otherwise
/// the link by wallet address.
Uri profileShareLink({String? username, String? address}) {
  final path = username != null && username.isNotEmpty
      ? '@$username'
      : 'a/${address!}';
  return Uri.parse('https://mallow.art/$path');
}
