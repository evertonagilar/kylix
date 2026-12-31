# Protocolos (-proto)
SYN-PROTO-001: -proto(nome, {campos}[, ordem]). Campos com nome ou _, tamanho fixo, default opcional, endian global big padrão, little/native ou local suportado. Tipos fixos u8/u16/u32/u64, i8/i16/i32/i64, byte, bits(N), f32/f64/float, <<_:N>>, #outro{}, alias fixo. Sem padding implícito; integer()/binary()/boolean() genéricos inválidos.
```erlang
-proto(header, {version = 1 :: u8(), id :: u32()}).
-spec write(non_neg_integer()) -> binary().
write(Id) -> <<#header{id = Id}/proto>>.
```
SEM-PROTO-001: _ reserva bits, escrita zero/leitura ignora. Pattern <<#header{id = Id}/proto, Rest/binary>> extrai campos citados; <<H:header/proto,...>> record inteiro (requisitos de variável nova/corpo) e <<_:header/proto,...>> pula. Escrita exige campos/defaults; fora da faixa erro badproto, literal conhecido pode falhar no compile. Refinement de campo não validado por simples leitura raw. Fora do bitstring é record nativo. -use_proto importa layouts externos; proto_info bits/size/fields. fixed_binary(N) refinamento de tamanho não proto. Evidência docs/PROTO.md/REFINAMENTOS.md; #113/#130, lib/kylix_ks.ks:protos/2, test-proto/test-refine.
