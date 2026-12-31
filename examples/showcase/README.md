# Kylix Showcase

São 25 aplicações curtas, independentes e tipadas. Consulte o [catálogo](../../docs/EXEMPLOS.md) para o cenário, comandos e resultados esperados de cada programa.

A partir da raiz do repositório:

```sh
make -j1 showcase
make -j1 test-showcase
```

O primeiro alvo gera os executáveis em `build/showcase/`; o segundo também executa os exemplos não interativos. Os serviços locais e o watcher têm instruções de teste nos guias. Os arquivos de `fixtures/` são dados fictícios de demonstração; nenhum manifesto é aplicado a um cluster.
