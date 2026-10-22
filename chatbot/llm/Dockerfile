# syntax=docker/dockerfile:1
# Servidor do modelo para a AWS: Ollama com o modelo já embutido na imagem, para
# que uma task nova suba sem baixar ~4,7 GB da internet.
#
# A mesma imagem roda em GPU e em CPU. A imagem do Ollama já traz as bibliotecas
# CUDA: numa instância g4dn com a AMI ECS de GPU e "resourceRequirements: GPU" na
# task definition, o ECS entrega a placa ao container e o Ollama a usa sozinho.
# Sem GPU, cai para CPU com OLLAMA_THREADS threads.
FROM ollama/ollama:latest

ARG LLM_MODEL=qwen2.5:7b
# vCPUs da instância do LLM (g4dn.xlarge = 4; c6i.2xlarge = 8)
ARG OLLAMA_THREADS=4

ENV OLLAMA_HOST=0.0.0.0:11434

RUN <<'EOF'
set -e
ollama serve &
PID=$!
for i in $(seq 1 30); do ollama list > /dev/null 2>&1 && break; sleep 1; done
ollama pull "${LLM_MODEL}"
printf 'FROM %s\nPARAMETER num_thread %s\n' "${LLM_MODEL}" "${OLLAMA_THREADS}" > /tmp/Modelfile
ollama create pokemart-llm -f /tmp/Modelfile
kill "$PID"
wait "$PID" || true
EOF

EXPOSE 11434
