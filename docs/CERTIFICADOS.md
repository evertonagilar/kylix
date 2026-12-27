# kylix_cert

Certificados para um programa que é a própria autoridade, quando não há uma pública. Fica em [`lib/kylix_cert.ks`](../lib/kylix_cert.ks) e roda também no Erlang oficial. O KLink e o Kaptain o usam.

```erlang
Ca  = kylix_cert:authority(~"meu site"),
Meu = kylix_cert:server([~"site.lan", ~"10.0.0.5"], Ca),
{Certificado, Chave} = kylix_cert:to_pem(Meu),
Digital = kylix_cert:fingerprint(Ca).
```

Quem se conecta não precisa do arquivo da autoridade, só da impressão digital, que chega por outro meio, como dentro de um convite:

```erlang
ssl:connect("site.lan", 443, [{verify, verify_peer} | kylix_cert:pinned(Digital)]).
```

O `ssl` do Erlang continua conferindo assinaturas, datas e nomes. A impressão digital só diz qual autoridade vale, no lugar da lista do sistema. É a mesma ideia do `--discovery-token-ca-cert-hash` do `kubeadm join`.

Para isso, o servidor precisa mandar a autoridade depois do certificado dele: no `certfile`, junte os dois PEM, nessa ordem.

| Função | O que faz |
|---|---|
| `authority(Nome)` | Uma autoridade nova |
| `server(Nomes, Autoridade)` | O certificado de um servidor, para esses nomes e endereços IP |
| `to_pem(Par)`, `from_pem(Certificado, Chave)` | Para arquivos, e de volta |
| `fingerprint(Par)` | SHA-256 do certificado, em 43 caracteres |
| `pinned(Digital)` | As opções do `ssl` de quem só confia nessa autoridade |

As chaves são da curva P-256, e a validade é de 10 anos. Não há lista de revogação: quem perde a chave da autoridade precisa criar outra e avisar quem confiava nela.

`make test-cert` tenta outra autoridade com o mesmo nome, um certificado de outro endereço e um que não podia assinar, e usa o `openssl verify -x509_strict` como juiz.
