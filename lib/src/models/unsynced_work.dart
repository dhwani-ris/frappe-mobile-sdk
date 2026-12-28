/// Work that exists only on this device: what a logout would destroy.
class UnsyncedWork {
  /// Documents not yet accepted by the server, counted per doctype.
  final Map<String, int> documents;

  /// Attachments not yet uploaded, including ones that failed or were refused.
  final int attachments;

  const UnsyncedWork({this.documents = const {}, this.attachments = 0});

  int get documentCount => documents.values.fold(0, (a, b) => a + b);
  bool get isEmpty => documentCount == 0 && attachments == 0;
  bool get isNotEmpty => !isEmpty;
}
