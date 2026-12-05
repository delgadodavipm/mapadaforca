# Mapa da Força

Sistema de montagem, controle e relatório de serviço da PMAM: mapa da força, status das viaturas (códigos SV do Manual 27), localização das VTRs, cartões-programa por equipe, ocorrências e produtividade.

## Arquivos

- `index.html`: o sistema (publicado pelo GitHub Pages).
- `sw.js`: permite que os avisos do cartão-programa apareçam como notificação no celular. Não guarda nada.
- `supabase.sql`: estrutura do banco (Supabase). Rode no SQL Editor.

## Uso rápido

1. **Comando**: entre com o login, abra o serviço e envie o link (ou QR code) às guarnições.
2. **Guarnição**: cadastra a VTR pelo código e passa a usar o link da VTR para status, localização e produtividade.
3. **Cartões-programa** (aba "Cartões"): designe a VTR de cada equipe. A guarnição vê no link o que fazer agora, a contagem regressiva, recebe aviso a cada horário e vê o perímetro no mapa. O comando acompanha quem está no ponto.

Os dados (cadastro de policiais, telefones, modelos, pontos e horários das operações) **não ficam neste repositório**: ficam no banco, protegidos por login e regras de acesso.
