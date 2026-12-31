# Concorrência e runtime
SEM-PROC-001: processos BEAM isolados, mailbox e envio assíncrono !, receive/after, links, monitors, supervisão OTP. receive escolhe mensagem que casa cláusula, timeout conforme construção; envio não assegura processamento ou exatamente uma vez; sem ordem global entre múltiplas origens. Falhas por processo, kill e rede conforme runtime. 
```erlang
-module(counter_process).
-export([loop/1]).
-spec loop(non_neg_integer()) -> ok.
loop(N) ->
    receive
        {increment, K} when is_integer(K), K >= 0 -> loop(N + K);
        stop -> ok
    end.
```
Mailbox API #196 não garante novo tipo de PID no parser; não inventar -mailbox. Stream pull/backpressure é contrato biblioteca, materializar implica consumo de memória.
SEM-RUNTIME-001: modelo de termos/BEAM, scheduler/JIT/memória são implementação (VM Rust e OTP referência). Não prometer performance ou toda OTP sem testes. [ARQUITETURA](../docs/ARQUITETURA.md), [USO](../docs/USO.md), test-vm/test-dist/test-otp/bifs. Conformance cobre comportamento observável, não tempos.
