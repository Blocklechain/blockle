// Transport-shaping tests: the real JSON-RPC / Esplora transport closures over
// an injected HttpSend seam — asserting request envelope, headers, URL
// composition, and response/error parsing with NO network. Plus a wiring check
// that buildWiredRegistry routes an adapter read through the injected sender.

import 'dart:convert';

import 'package:blockle_app/multichain/chains/chain_adapter.dart';
import 'package:blockle_app/multichain/chains/registry.dart';
import 'package:blockle_app/services/transports.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('jsonRpc shaping', () {
    test('builds a JSON-RPC 2.0 envelope and returns result', () async {
      HttpReq? seen;
      final fn = jsonRpc('https://rpc.example/eth', send: (req) async {
        seen = req;
        return const HttpReply(200, '{"jsonrpc":"2.0","id":1,"result":"0x10"}');
      });
      final res = await fn('eth_getBalance', ['0xabc', 'latest']);
      expect(res, '0x10');
      expect(seen!.method, 'POST');
      expect(seen!.url, 'https://rpc.example/eth');
      expect(seen!.headers['content-type'], 'application/json');
      final body = jsonDecode(seen!.body!) as Map<String, dynamic>;
      expect(body['jsonrpc'], '2.0');
      expect(body['method'], 'eth_getBalance');
      expect(body['params'], ['0xabc', 'latest']);
      expect(body['id'], isA<int>());
    });

    test('surfaces a JSON-RPC error object as a thrown message', () async {
      final fn = jsonRpc('https://rpc.example', send: (req) async =>
          const HttpReply(200, '{"error":{"code":-32000,"message":"boom"}}'));
      expect(() => fn('eth_call', const []),
          throwsA(predicate((e) => '$e'.contains('boom'))));
    });

    test('a non-2xx HTTP status throws', () async {
      final fn = jsonRpc('https://rpc.example',
          send: (req) async => const HttpReply(503, 'nope'));
      expect(() => fn('eth_chainId', const []), throwsStateError);
    });

    test('merges caller headers over the json content-type default', () async {
      HttpReq? seen;
      final fn = jsonRpc('https://rpc.example',
          headers: {'authorization': 'Bearer k'}, send: (req) async {
        seen = req;
        return const HttpReply(200, '{"result":1}');
      });
      await fn('eth_chainId', const []);
      expect(seen!.headers['authorization'], 'Bearer k');
      expect(seen!.headers['content-type'], 'application/json');
    });
  });

  group('esplora shaping', () {
    test('GET composes base + path and returns the body', () async {
      HttpReq? seen;
      final fn = esploraGet('https://esplora/api', send: (req) async {
        seen = req;
        return const HttpReply(200, 'BODY');
      });
      final out = await fn('/address/abc');
      expect(out, 'BODY');
      expect(seen!.method, 'GET');
      expect(seen!.url, 'https://esplora/api/address/abc');
    });

    test('POST sends text/plain body and composes the URL', () async {
      HttpReq? seen;
      final fn = esploraPost('https://esplora/api', send: (req) async {
        seen = req;
        return const HttpReply(200, 'txid');
      });
      final out = await fn('/tx', 'DEADBEEF');
      expect(out, 'txid');
      expect(seen!.method, 'POST');
      expect(seen!.url, 'https://esplora/api/tx');
      expect(seen!.headers['content-type'], 'text/plain');
      expect(seen!.body, 'DEADBEEF');
    });

    test('a non-2xx status throws', () async {
      final fn = esploraGet('https://esplora/api',
          send: (req) async => const HttpReply(404, 'missing'));
      expect(() => fn('/address/x'), throwsStateError);
    });
  });

  group('typedPost shaping', () {
    test('POSTs with the explicit content-type and does NOT throw on 4xx', () async {
      HttpReq? seen;
      final fn = typedPost('https://provider', 'application/json', send: (req) async {
        seen = req;
        return const HttpReply(400, '{"error":"bad"}');
      });
      // A 4xx must NOT throw — the account-model adapters parse the provider's
      // own error document themselves.
      final out = await fn('/submit', '{"x":1}');
      expect(out, '{"error":"bad"}');
      expect(seen!.method, 'POST');
      expect(seen!.url, 'https://provider/submit');
      expect(seen!.headers['content-type'], 'application/json');
      expect(seen!.body, '{"x":1}');
    });
  });

  // Regression guard for the broadcast-transport content-type defect: the
  // generic text/plain esploraPost was injected into the account-model chains,
  // overriding each adapter's correct content-type. Koios 404s on text/plain
  // (verified against the live host), breaking Cardano getBalance AND buildSend;
  // Horizon and octez reject a mis-typed broadcast. buildWiredRegistry must wire
  // each of these three with its own content-type.
  group('buildWiredRegistry content-types (account-model chains)', () {
    HttpReq firstPost(List<HttpReq> reqs) =>
        reqs.firstWhere((r) => r.method == 'POST');

    test('Cardano reads (POST /address_utxos) use application/json, not text/plain',
        () async {
      final reqs = <HttpReq>[];
      final reg = buildWiredRegistry(send: (req) async {
        reqs.add(req);
        return const HttpReply(200, '[]'); // empty UTXO set -> zero balance
      });
      await reg.get('cardano').getBalance(
          'addr1qxck2nvul0ptkc2dgw3y9mr8u5dknvzw6hr02lv5x3ndlt0trp6vcl9fydj5a5fy8e2m3hwq07h3n5vr0q4q0zqgqsq0kp0wh');
      final post = firstPost(reqs);
      expect(post.url, contains('/address_utxos'));
      expect(post.headers['content-type'], 'application/json');
    });

    test('Stellar broadcast (POST /transactions) uses x-www-form-urlencoded',
        () async {
      final reqs = <HttpReq>[];
      final reg = buildWiredRegistry(send: (req) async {
        reqs.add(req);
        return const HttpReply(200, '{"hash":"h","successful":true}');
      });
      final res = await reg.get('stellar').broadcast(const BuiltTx(
            chain: 'stellar',
            raw: 'AAAAAgAAAA==', // a base64 envelope (content is irrelevant here)
            txid: 'tx',
            fee: '100',
            summary: SendRequest(to: 'G', amount: '1'),
          ));
      expect(res.accepted, isTrue);
      final post = firstPost(reqs);
      expect(post.url, contains('/transactions'));
      expect(post.headers['content-type'], 'application/x-www-form-urlencoded');
      expect(post.body, startsWith('tx=')); // form field
    });

    test('Tezos broadcast (POST /injection/operation) uses application/json',
        () async {
      final reqs = <HttpReq>[];
      final reg = buildWiredRegistry(send: (req) async {
        reqs.add(req);
        return const HttpReply(200, '"opABC"');
      });
      final res = await reg.get('tezos').broadcast(const BuiltTx(
            chain: 'tezos',
            raw: 'deadbeef',
            txid: 'edsig',
            fee: '1420',
            summary: SendRequest(to: 'tz1', amount: '1'),
          ));
      expect(res.txid, 'opABC');
      final post = firstPost(reqs);
      expect(post.url, contains('/injection/operation'));
      expect(post.headers['content-type'], 'application/json');
      expect(post.body, '"deadbeef"'); // JSON-encoded injection hex
    });
  });

  group('buildWiredRegistry', () {
    test('routes a UTXO balance read through the injected sender', () async {
      final urls = <String>[];
      final reg = buildWiredRegistry(send: (req) async {
        urls.add(req.url);
        return const HttpReply(
            200, '{"chain_stats":{"funded_txo_sum":1000,"spent_txo_sum":200}}');
      });
      final bals = await reg.get('bitcoin').getBalance('bc1qexample');
      expect(bals.single.confirmed, '800'); // 1000 - 200
      expect(urls.single, contains('/address/bc1qexample'));
    });

    test('routes an EVM balance read through the injected sender', () async {
      final methods = <String>[];
      final reg = buildWiredRegistry(
        endpoints: const {
          'ethereum': EndpointCfg(rpcUrl: 'https://rpc.test/eth', chainId: 1),
        },
        tokens: const {'ethereum': []}, // skip token eth_calls
        send: (req) async {
          methods.add((jsonDecode(req.body!) as Map)['method'] as String);
          return const HttpReply(200, '{"result":"0x0"}');
        },
      );
      final bals = await reg.get('ethereum').getBalance('0xabc');
      expect(bals.first.confirmed, '0');
      expect(methods, contains('eth_getBalance'));
    });
  });
}
