# Primeiros passos: compilar e gerar executáveis

Os comandos abaixo podem ser copiados na ordem. Todas as opções do `kylix build` estão em [EXECUTAVEL.md](EXECUTAVEL.md).

## 1. Preparar

Na pasta do Kylix, uma vez:

```bash
make vm          # compila a VM e as bibliotecas; precisa de Docker e Rust
make wrapper     # cria os comandos erl, erlc, escript, epmd e kylix em ~/.local/bin
```

Se você não quer trocar o `erl` do computador, pule o `make wrapper` e use este comando no terminal do teste:

```bash
export PATH=$PWD/build/otp/bin:$PATH
```

Para conferir se é o Kylix que responde:

```bash
erl -version     # Erlang (SMP,ASYNC_THREADS) (Kylix) emulator version 17.1.4
```

## 2. Compilar e executar

```bash
mkdir -p /tmp/kylix-teste && cd /tmp/kylix-teste
cat > ola.erl <<'FIM'
-module(ola).
-export([main/1]).

-spec saudacao(string()) -> string().
saudacao(Nome) -> "Olá, " ++ Nome ++ "!".

main([]) -> io:format("uso: ola nome...~n"), halt(1);
main(Nomes) -> [io:format("~ts~n", [saudacao(N)]) || N <- Nomes].
FIM

erlc ola.erl                                        # cria ola.beam
erl -noshell -eval 'ola:main(["Ana"]), halt().'     # Olá, Ana!
```

## 3. Gerar um executável

```bash
kylix build ola.erl      # ola: 5.9 MB, with kernel stdlib
./ola Ana João
```

Para provar que ele não depende de nada do seu computador, execute-o em um Debian sem Erlang:

```bash
docker run --rm -e LANG=C.UTF-8 -v $PWD/ola:/ola:ro debian:bookworm-slim /ola Ana
```

## 4. Ver um erro de tipo

```bash
cat > erro.erl <<'FIM'
-module(erro).
-export([main/1]).
main(_) -> length({a, b}).
FIM

erlc erro.erl                  # avisa e cria o erro.beam
erlc +type_errors erro.erl     # avisa e falha
kylix build erro.erl           # também falha: não cria o executável
```

## 5. Um site em um arquivo

O servidor HTTP é o Cowboy, que não vem com o Kylix. Um comando do projeto o baixa e compila:

```bash
make -C /dados/devops/IA/kylix build/deps/.cowboy     # a pasta do Kylix
DEPS=/dados/devops/IA/kylix/build/deps

cat > site.erl <<'FIM'
-module(site).
-export([main/1, index/1, soma/1]).
-route({"/", [get], index}).
-route({"/soma/<int:a>/<int:b>", [get], soma}).

main(_) ->
    {ok, Porta} = kylix_flash:run(?MODULE, #{port => 8090}),
    io:format("http://localhost:~w~n", [Porta]),
    timer:sleep(infinity).

index(_) -> <<"<h1>Kylix</h1>">>.
soma(#{args := #{a := A, b := B}}) -> #{soma => A + B}.
FIM

kylix build -pa $DEPS/cowboy/ebin -pa $DEPS/cowlib/ebin -pa $DEPS/ranch/ebin site.erl
./site
```

Em outro terminal:

```bash
curl http://localhost:8090/soma/2/3      # {"soma":5}
```

`Ctrl+C` encerra o site.

## Se algo falhar

| Mensagem | O que fazer |
| :--- | :--- |
| `kylix: command not found` | Repita o `make wrapper`, ou o `export PATH` do passo 1 |
| `Warning: modules called and not found` | Inclua a pasta desses módulos com `-pa` |
| `does not export main/1` | O primeiro arquivo do comando precisa ter `main/1` |
| `all of them are full, and there is no file for the rest` | Aponte `KYLIX_SWAP` para uma pasta em que se possa gravar, ou aumente `KYLIX_TARGET` |
