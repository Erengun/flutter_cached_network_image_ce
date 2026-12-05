import 'dart:io';

/// Whether [error] is a socket or TLS failure.
///
/// `IOClient` wraps these in `ClientException` while sending, but passes
/// them through unchanged when the connection drops mid-body.
bool isSocketError(Object error) =>
    error is SocketException || error is TlsException;
