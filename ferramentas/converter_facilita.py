#!/usr/bin/env python3
"""Converte uma vistoria exportada da Facilita Vistoria para o formato de
snapshot da Renova (ver renova-app/lib/dados/snapshot_vistoria.dart e
painel-src/src/dados/snapshot.ts).

Nao grava nada no servidor: so escreve, na pasta de saida, o snapshot, as
linhas de app_fotos, as fotos ja renomeadas com o caminho do Storage e um
relatorio do que nao coube. Nenhum dado de cliente fica no repositorio.

Uso:
  python3 converter_facilita.py \
      --json CAMINHO/JSON-API-Agendamento-....json \
      --fotos CAMINHO/pasta-do-zip \
      --laudo-txt CAMINHO/texto-do-laudo.txt \
      --vistoria-id <uuid da vistoria na Renova> \
      --vistoriador-email <email> \
      --saida CAMINHO/saida
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import pathlib
import re
import shutil
import sys
import unicodedata
import uuid

# Fuso do Brasil: a Facilita grava data e hora local sem fuso.
FUSO = dt.timezone(dt.timedelta(hours=-3))
# Espaco de nomes fixo: rodar de novo gera os mesmos ids (nao duplica foto).
NS = uuid.UUID('6f1b9c2a-4a4e-5d7b-9c3e-2f8a1d0b7e55')

MEDIDOR_POR_CODIGO = {'ENERGIA': 'energia', 'AGUA': 'agua', 'GAS': 'gas'}
ROTULO_MEDIDOR = {'energia': 'Medidor de energia', 'agua': 'Medidor de água', 'gas': 'Medidor de gás'}


def sem_acento(s: str) -> str:
    return ''.join(c for c in unicodedata.normalize('NFKD', s) if not unicodedata.combining(c))


def chave(s: str) -> str:
    """Texto normalizado para comparar (sem acento, so letras e numeros)."""
    return re.sub(r'[^a-z0-9]+', '', sem_acento(s).lower())


def quando(texto: str) -> str | None:
    """'18/12/2026 11:39:50' (hora local do Brasil) -> ISO em UTC."""
    texto = (texto or '').strip()
    if not texto:
        return None
    try:
        local = dt.datetime.strptime(texto, '%d/%m/%Y %H:%M:%S').replace(tzinfo=FUSO)
    except ValueError:
        return None
    return local.astimezone(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z')


# ---------------------------------------------------------------- nomes
def ler_nomes(caminho: pathlib.Path) -> list[dict]:
    """Le o texto do laudo de origem e devolve [{nome, itens:[{nome, inicio}]}].

    O laudo traz '1. Frente do Imovel' e '1.1 - Paredes: descricao...'.
    So os NOMES sao usados; a descricao serve para casar com o JSON.
    """
    ambientes: list[dict] = []
    for linha in caminho.read_text(encoding='utf-8', errors='replace').splitlines():
        linha = linha.strip()
        m = re.fullmatch(r'(\d+)\.\s+(\S.*)', linha)
        if m:
            ambientes.append({'numero': int(m.group(1)), 'nome': m.group(2).strip(), 'itens': []})
            continue
        m = re.fullmatch(r'(\d+)\.(\d+)\s*-\s*([^:]{1,60}):\s*(.*)', linha)
        if m and ambientes and int(m.group(1)) == ambientes[-1]['numero']:
            ambientes[-1]['itens'].append({'nome': m.group(3).strip(), 'inicio': m.group(4).strip()})
    return ambientes


def casar_ambientes(ambientes_json: list[dict], nomes: list[dict]) -> dict[int, dict]:
    """Casa cada ambiente do JSON (pela descricao dos itens) com o bloco de nomes.

    Devolve {indice no JSON: bloco de nomes}. A ordem do laudo de origem pode
    ser outra, por isso o casamento e pela descricao, nao pela posicao.
    """
    casados: dict[int, dict] = {}
    usados: set[int] = set()
    for i, amb in enumerate(ambientes_json):
        obs = [chave(it.get('observacao') or '') for it in amb['vistoriaambienteitens']]
        for j, bloco in enumerate(nomes):
            if j in usados or len(bloco['itens']) != len(obs):
                continue
            if all(o.startswith(chave(it['inicio'])[:40]) and chave(it['inicio']) for it, o in zip(bloco['itens'], obs)):
                casados[i] = bloco
                usados.add(j)
                break
    return casados


def partir_nome(nome_laudo: str, complemento: str) -> tuple[str, str]:
    """'Garagem E Hall de Entrada' + 'e hall de entrada' -> ('Garagem', 'e hall de entrada')."""
    complemento = (complemento or '').strip()
    if not complemento:
        return nome_laudo.strip(), ''
    corte = len(complemento)
    if chave(nome_laudo[-corte:]) == chave(complemento):
        return nome_laudo[:-corte].strip(), nome_laudo[-corte:].strip()
    return nome_laudo.strip(), complemento


# ---------------------------------------------------------------- conversao
def converter(args) -> dict:
    bruto = json.loads(pathlib.Path(args.json).read_text(encoding='utf-8'))
    raiz = pathlib.Path(args.fotos)
    vid = args.vistoria_id
    nomes = ler_nomes(pathlib.Path(args.laudo_txt))
    ambientes_json = bruto['vistoriaambientes']
    casados = casar_ambientes(ambientes_json, nomes)

    pendencias: list[str] = []
    codigos_sem_depara: dict[str, set] = {'idmaterial': set(), 'idpintura': set(), 'idcor': set(), 'idestado': set()}

    ambientes: list[dict] = []
    itens: list[dict] = []
    # idvistoriaambiente -> (nome mostrado, [ids dos itens na ordem], [nomes dos itens])
    por_ambiente_origem: dict[str, dict] = {}

    for i, amb in enumerate(ambientes_json):
        bloco = casados.get(i)
        if bloco is None:
            pendencias.append(f'ambiente {i + 1} do JSON sem correspondencia no laudo de origem: ficou sem nome')
        complemento_json = (amb.get('complemento') or '').strip()
        nome, complemento = partir_nome(bloco['nome'] if bloco else f'Ambiente {i + 1}', complemento_json)
        amb_id = str(uuid.uuid5(NS, f'{vid}:ambiente:{amb["idvistoriaambiente"]}'))
        ambientes.append({
            'id': amb_id,
            'vistoria_id': vid,
            'nome': nome,
            'complemento': complemento,
            'observacao': (amb.get('observacao') or '').strip(),
            'ordem': i + 1,
            'faxina': None,
            'faxina_texto': '',
            'extra': 0,
        })
        mostrado = ' '.join(x for x in (nome, complemento) if x)
        ids_itens: list[str] = []
        nomes_itens: list[str] = []
        for k, it in enumerate(amb['vistoriaambienteitens']):
            nome_item = bloco['itens'][k]['nome'] if bloco else f'Item {k + 1}'
            item_id = str(uuid.uuid5(NS, f'{vid}:item:{it["idambienteitem"]}'))
            for campo in codigos_sem_depara:
                if it.get(campo) not in (None, '', 0):
                    codigos_sem_depara[campo].add(it[campo])
            itens.append({
                'id': item_id,
                'ambiente_id': amb_id,
                'nome': nome_item,
                # A descricao e o `observacao` do vistoriador, como esta.
                'descricao': (it.get('observacao') or '').strip(),
                'quantidade': int(it.get('quantidade') or 1),
                # Sem o de-para dos codigos da origem, estes campos ficam vazios.
                'material': '', 'pintura': '', 'cor': '', 'estado': '',
                'ordem': k + 1,
                'subitem': 0,
                'cantos': 0,
                'pai_id': None,
                'ficha': '',
                'entrada_item_id': None,
                'entrada_texto': '',
                'situacao': '',
                'classificacao': '',
                'reparo': '',
                'copiloto': None,
            })
            ids_itens.append(item_id)
            nomes_itens.append(nome_item)
            if not (it.get('observacao') or '').strip():
                pendencias.append(f'item {mostrado} / {nome_item}: sem descricao na origem')
        por_ambiente_origem[amb['idvistoriaambiente']] = {
            'mostrado': mostrado, 'itens': ids_itens, 'nomes': nomes_itens,
        }

    # ---------------- medidores (a origem traz so 'ligada', sem leitura)
    medidores: list[dict] = []
    for tipo, campo_estado, campo_leitura in (
        ('energia', 'medidorenergia', 'leituraenergia'),
        ('agua', 'medidoragua', 'leituraagua'),
        ('gas', 'medidorgas', 'leituragas'),
    ):
        estado = (bruto.get(campo_estado) or '').strip().lower()
        if not estado:
            continue
        ligado = 1 if estado.startswith('ligad') else 0 if estado.startswith('desligad') else None
        if ligado is None:
            pendencias.append(f'medidor {tipo}: estado "{estado}" nao reconhecido; ficou sem "ligado"')
        medidores.append({
            'vistoria_id': vid, 'tipo': tipo, 'ligado': ligado,
            'numero': '', 'leitura': (bruto.get(campo_leitura) or '').strip(), 'nao_possui': 0,
        })

    # ---------------- fotos
    fotos: list[dict] = []
    linhas_app_fotos: list[dict] = []
    fora: list[str] = []
    destino = pathlib.Path(args.saida) / 'fotos'
    destino.mkdir(parents=True, exist_ok=True)

    for f in bruto.get('vistoriafotos', []):
        rel = (f.get('arquivoZip') or '').strip()
        arquivo = raiz / rel
        if not rel or not arquivo.is_file():
            fora.append(f'foto {f.get("idFoto")}: arquivo {rel!r} nao esta no pacote')
            continue
        tipo_codigo = (f.get('tipoCodigo') or '').upper()
        amb_origem = (f.get('idvistoriaambiente') or '').strip()

        if tipo_codigo in MEDIDOR_POR_CODIGO:
            tipo = MEDIDOR_POR_CODIGO[tipo_codigo]
            if not any(m['tipo'] == tipo for m in medidores):
                fora.append(f'foto {rel}: medidor {tipo} nao existe na vistoria')
                continue
            item_id = f'medidor:{vid}:{tipo}'
            nome_ambiente, nome_item = 'Medidores', ROTULO_MEDIDOR[tipo]
        elif amb_origem in por_ambiente_origem:
            dados = por_ambiente_origem[amb_origem]
            # Nome do arquivo: AA-II-NOME_NN.JPEG -> II e a posicao do item no ambiente.
            m = re.match(r'(\d+)-(\d+)-(.+?)_\d+\.[A-Za-z]+$', arquivo.name)
            if not m:
                fora.append(f'foto {rel}: nome fora do padrao AA-II-NOME_NN')
                continue
            pos = int(m.group(2))
            if not 1 <= pos <= len(dados['itens']):
                fora.append(f'foto {rel}: item {pos} nao existe no ambiente {dados["mostrado"]}')
                continue
            esperado, achado = chave(dados['nomes'][pos - 1]), chave(m.group(3))
            if esperado != achado:
                fora.append(f'foto {rel}: nome do arquivo ({achado}) difere do item ({esperado})')
                continue
            item_id = dados['itens'][pos - 1]
            nome_ambiente, nome_item = dados['mostrado'], dados['nomes'][pos - 1]
        else:
            fora.append(f'foto {rel}: sem item correspondente (tipo {tipo_codigo!r})')
            continue

        dados_bin = arquivo.read_bytes()
        foto_id = str(uuid.uuid5(NS, f'{vid}:foto:{f["idFoto"]}'))
        caminho = f'{vid}/{foto_id}.jpg'
        sha = hashlib.sha256(dados_bin).hexdigest()
        capturada = quando(f.get('dataCriacao') or '')
        if capturada is None:
            pendencias.append(f'foto {rel}: sem data de captura na origem')
        fotos.append({
            'id': foto_id, 'vistoria_id': vid, 'item_id': item_id,
            'ambiente': nome_ambiente, 'item': nome_item,
            'midia': 'foto', 'oculta': 0, 'origem': args.origem, 'lente': '',
            'marcacao': None, 'nitidez': None,
            'sha256': sha, 'bytes': len(dados_bin),
            'capturada_em': capturada, 'storage_path': caminho,
        })
        linhas_app_fotos.append({
            'id': foto_id, 'vistoria_id': vid, 'item_id': item_id, 'storage_path': caminho,
            'sha256': sha, 'bytes': len(dados_bin), 'midia': 'foto',
            'capturada_em': capturada, 'confirmada': True, 'confirmada_em': capturada,
            'vistoriador_email': args.vistoriador_email, 'origem': args.origem,
        })
        shutil.copyfile(arquivo, destino / f'{foto_id}.jpg')
        if args.miniaturas:
            gerar_miniatura(arquivo, destino / f'{foto_id}.mini.jpg')

    fotos.sort(key=lambda x: (x['capturada_em'] or '', x['id']))
    snapshot = {
        'versao': 1,
        'vistoria': json.loads(pathlib.Path(args.vistoria_base).read_text(encoding='utf-8')),
        'ambientes': ambientes,
        'itens': itens,
        'medidores': medidores,
        'fotos': fotos,
    }
    relatorio = {
        'ambientes': len(ambientes),
        'itens': len(itens),
        'itens_sem_descricao': sum(1 for i in itens if not i['descricao']),
        'medidores': len(medidores),
        'fotos': len(fotos),
        'fotos_na_origem': len(bruto.get('vistoriafotos', [])),
        'itens_sem_foto': sorted({i['id'] for i in itens} - {f['item_id'] for f in fotos}),
        'codigos_sem_depara': {k: sorted(v) for k, v in codigos_sem_depara.items() if v},
        'fora': fora,
        'pendencias': pendencias,
    }
    saida = pathlib.Path(args.saida)
    (saida / 'snapshot.json').write_text(json.dumps(snapshot, ensure_ascii=False, indent=1), encoding='utf-8')
    (saida / 'app_fotos.json').write_text(json.dumps(linhas_app_fotos, ensure_ascii=False, indent=1), encoding='utf-8')
    (saida / 'relatorio.json').write_text(json.dumps(relatorio, ensure_ascii=False, indent=1), encoding='utf-8')
    return relatorio


def gerar_miniatura(origem: pathlib.Path, destino: pathlib.Path, lado: int = 480) -> None:
    """Miniatura `.mini.jpg` ao lado da foto, como o app faz."""
    from PIL import Image, ImageOps

    with Image.open(origem) as im:
        im = ImageOps.exif_transpose(im).convert('RGB')
        im.thumbnail((lado, lado), Image.LANCZOS)
        im.save(destino, 'JPEG', quality=72, optimize=True)


def principal(argv=None) -> int:
    p = argparse.ArgumentParser(description='Converte vistoria da Facilita para o snapshot da Renova.')
    p.add_argument('--json', required=True)
    p.add_argument('--fotos', required=True)
    p.add_argument('--laudo-txt', required=True)
    p.add_argument('--vistoria-id', required=True)
    p.add_argument('--vistoriador-email', required=True)
    p.add_argument('--vistoria-base', required=True,
                   help='JSON com o bloco "vistoria" que ja esta no servidor (mantem agenda_id, tipo e codigo RV)')
    p.add_argument('--saida', required=True)
    p.add_argument('--origem', default='galeria', help='valor do campo origem das fotos')
    p.add_argument('--miniaturas', action='store_true')
    args = p.parse_args(argv)
    pathlib.Path(args.saida).mkdir(parents=True, exist_ok=True)
    r = converter(args)
    print(json.dumps({k: v for k, v in r.items() if k != 'fora'}, ensure_ascii=False, indent=1))
    print(f'fora: {len(r["fora"])}')
    return 0


if __name__ == '__main__':
    sys.exit(principal())
