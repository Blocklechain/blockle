// Blockle business ORGANIZATION / team / KYB client (Flutter wallet) — Dart.
//
// Talks to the accounts service's LIVE /account/api/orgs/* endpoints as a native
// wallet (bearer = the signed-in account session). Mirrors backup_client.dart's
// request shape (`x-blockle-client: wallet` + Bearer). The server owns all RBAC
// (capability STRINGS via ROLE_CAPS) and the fail-closed AI-KYB gate; this is
// just the wire. Shapes match server.js orgSummary/memberView/inviteView/
// kybView/publishEligibility.
import 'dart:convert';
import 'package:http/http.dart' as http;

const String kDefaultOrigin = 'https://blockle.org';

/// The four team roles. Mirrors ORG_ROLES in services/accounts/src/orgs.js.
const List<String> kOrgRoles = ['owner', 'admin', 'fulfillment', 'driver'];

/// Roles a teammate can be invited to. (Only the owner may invite an admin —
/// the server enforces that; we still show it and surface the server error.)
const List<String> kInvitableRoles = ['admin', 'fulfillment', 'driver'];

String orgRoleLabel(String role) {
  switch (role) {
    case 'owner':
      return 'Owner';
    case 'admin':
      return 'Admin';
    case 'fulfillment':
      return 'Fulfillment';
    case 'driver':
      return 'Driver';
    default:
      return role;
  }
}

String orgRoleBlurb(String role) {
  switch (role) {
    case 'owner':
      return 'Full control: team, store, KYB, orders.';
    case 'admin':
      return 'Invite teammates, submit KYB, manage orders.';
    case 'fulfillment':
      return 'See the team and fulfill orders.';
    case 'driver':
      return 'See assigned deliveries.';
    default:
      return '';
  }
}

/// True if a role's capability list (cap strings from the org detail) grants [cap].
bool hasCap(List? caps, String cap) =>
    caps != null && caps.whereType<String>().contains(cap);

/// Extract the combined invite token (`id.token`) from a pasted accept link or a
/// bare code. The live accept URL is `…/account/business?invite=ID.TOKEN`.
String parseInviteCode(String raw) {
  final t = raw.trim();
  final m = RegExp(r'[?&]invite=([A-Za-z0-9_\-.]+)').firstMatch(t) ??
      RegExp(r'[?&]token=([A-Za-z0-9_\-.]+)').firstMatch(t);
  if (m != null) return m.group(1)!;
  return t;
}

class OrgClient {
  OrgClient({this.origin = kDefaultOrigin, http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  final String origin;
  final http.Client _http;

  Future<Map<String, dynamic>> _req(String method, String path,
      {String? token, Map<String, dynamic>? body}) async {
    final headers = <String, String>{'x-blockle-client': 'wallet'};
    if (body != null) headers['Content-Type'] = 'application/json';
    if (token != null) headers['Authorization'] = 'Bearer $token';
    final req = http.Request(method, Uri.parse('$origin$path'))
      ..headers.addAll(headers);
    if (body != null) req.body = json.encode(body);
    final resp = await http.Response.fromStream(await _http.send(req));
    final data = resp.body.isEmpty
        ? <String, dynamic>{}
        : json.decode(resp.body) as Map<String, dynamic>;
    if (resp.statusCode >= 400) {
      throw OrgException(
          (data['error'] ?? data['message'] ?? 'http ${resp.statusCode}')
              .toString(),
          resp.statusCode);
    }
    return data;
  }

  /// Orgs the signed-in account belongs to (each an orgSummary with `myRole`).
  Future<List<Map<String, dynamic>>> myOrgs(String token) async {
    final d = await _req('GET', '/account/api/orgs', token: token);
    return ((d['orgs'] as List?) ?? const [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
  }

  /// Create a business org; caller becomes owner. Returns the orgSummary.
  Future<Map<String, dynamic>> createOrg(String token, String name) async {
    final d = await _req('POST', '/account/api/orgs',
        token: token, body: {'name': name});
    return (d['org'] as Map).cast<String, dynamic>();
  }

  /// Org detail: {org: orgSummary, caps: [cap strings], members?, kyb?}.
  Future<Map<String, dynamic>> detail(String token, String orgId) async {
    return _req('GET', '/account/api/orgs/$orgId', token: token);
  }

  /// Invite a teammate by email. Returns {invite, acceptUrl, emailed, openItems}.
  Future<Map<String, dynamic>> invite(
      String token, String orgId, String email, String role) async {
    return _req('POST', '/account/api/orgs/$orgId/invites',
        token: token, body: {'email': email, 'role': role});
  }

  /// Pending/!pending invites for an org.
  Future<List<Map<String, dynamic>>> invites(String token, String orgId) async {
    final d = await _req('GET', '/account/api/orgs/$orgId/invites', token: token);
    return ((d['invites'] as List?) ?? const [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
  }

  /// Revoke a pending invite.
  Future<void> revokeInvite(String token, String orgId, String inviteId) async {
    await _req('POST', '/account/api/orgs/$orgId/invites/$inviteId/revoke',
        token: token, body: const {});
  }

  /// Public invite preview (no auth): {email, role, orgName, expiresAt}.
  Future<Map<String, dynamic>> previewInvite(String inviteCode) async {
    final d = await _req('GET',
        '/account/api/orgs/invites/lookup?token=${Uri.encodeQueryComponent(inviteCode)}');
    return (d['invite'] as Map).cast<String, dynamic>();
  }

  /// Accept an invite as the signed-in account (email must match). Returns org.
  Future<Map<String, dynamic>> acceptInvite(
      String token, String inviteCode) async {
    final d = await _req('POST', '/account/api/orgs/invites/accept',
        token: token, body: {'token': inviteCode});
    return (d['org'] as Map).cast<String, dynamic>();
  }

  /// Submit KYB (owner/admin). [fields] carries legalName, registrationId,
  /// address, contactName, contactEmail, ownerAttested, ageAttested21, cannabis
  /// (+ licenseNumber/licenseState/cannabisTermsVersion when cannabis).
  /// Returns {kyb, publish}.
  Future<Map<String, dynamic>> submitKyb(
      String token, String orgId, Map<String, dynamic> fields) async {
    return _req('POST', '/account/api/orgs/$orgId/kyb',
        token: token, body: fields);
  }

  /// Current KYB status + publish eligibility: {kyb, publish}.
  Future<Map<String, dynamic>> kyb(String token, String orgId) async {
    return _req('GET', '/account/api/orgs/$orgId/kyb', token: token);
  }
}

/// Thrown on a non-2xx org API response; carries the HTTP status.
class OrgException implements Exception {
  OrgException(this.message, this.status);
  final String message;
  final int status;
  @override
  String toString() => message;
}
