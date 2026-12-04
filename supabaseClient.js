// supabaseClient.js
// Módulo de integração Supabase JS v2 para o projeto De Olho na Rua
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const SUPABASE_URL = 'https://xnsiuhwbyyjcmpzfdlzy.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_P9t1j0Y7G_diGz0is06egA_DN7PjLld';

export const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY);

// false enquanto as constantes acima ainda forem os valores de exemplo.
// O index.html usa isso para decidir entre o modo real e o modo demonstração.
export const supabaseConfigurado =
  !SUPABASE_URL.includes('SEU-PROJETO') && !SUPABASE_ANON_KEY.includes('SUA-CHAVE');

// =====================================================================
// 1. AUTENTICAÇÃO E PERFIL
// =====================================================================

export async function cadastrarCidadao({ email, password, telefone }) {
  // O telefone vai nos metadados e é gravado (normalizado e único) no schema
  // privado "identidade" pela trigger identidade.criar_conta().
  const { data, error } = await supabase.auth.signUp({
    email,
    password,
    options: {
      data: { telefone }
    }
  });
  if (error) throw error;
  return data; // data.session é null quando a confirmação de e-mail está ativa
}

export async function login({ email, password }) {
  const { data, error } = await supabase.auth.signInWithPassword({
    email,
    password
  });
  if (error) throw error;
  return data;
}

export async function logout() {
  const { error } = await supabase.auth.signOut();
  if (error) throw error;
}

export async function obterPerfilAtual() {
  const { data: { user }, error: authError } = await supabase.auth.getUser();
  if (authError || !user) return null;

  const { data: perfil, error } = await supabase
    .from('perfis')
    .select('id, nome, perfil, criado_em')
    .eq('id', user.id)
    .single();

  if (error) throw error;
  return perfil;
}

// =====================================================================
// 2. LEITURA (VIEWS PÚBLICAS E DADOS AUXILIARES)
// =====================================================================

export async function listarCategoriasEStatus() {
  const [resCat, resStatus] = await Promise.all([
    supabase.from('categorias').select('id, nome, peso_risco').order('id'),
    supabase.from('status').select('id, nome, ordem').order('ordem')
  ]);

  if (resCat.error) throw resCat.error;
  if (resStatus.error) throw resStatus.error;

  return {
    categorias: resCat.data,
    status: resStatus.data
  };
}

export async function listarOcorrencias({ apenasAtivas = true, categoriaId = null } = {}) {
  let query = supabase
    .from('vw_ocorrencias')
    .select('*')
    .order('prioridade', { ascending: false })
    .order('criado_em', { ascending: false });

  if (apenasAtivas) {
    query = query.neq('status', 'resolvido');
  }

  if (categoriaId) {
    query = query.eq('categoria_id', categoriaId);
  }

  const { data, error } = await query;
  if (error) throw error;
  return data;
}

export async function listarMidiasDaOcorrencia(ocorrenciaId) {
  const { data, error } = await supabase
    .from('vw_midias_publicas')
    .select('id, url_foto, enviado_em')
    .eq('ocorrencia_id', ocorrenciaId)
    .order('enviado_em', { ascending: true });

  if (error) throw error;
  return data;
}

export async function obterRankingRegioes() {
  const { data, error } = await supabase
    .from('vw_ranking_regioes')
    .select('*')
    .order('prioridade_total', { ascending: false });

  if (error) throw error;
  return data;
}

// =====================================================================
// 3. RPCs (GEOLOCALIZAÇÃO, CRIAÇÃO E GESTÃO)
// =====================================================================

export async function buscarProximas({ lat, lng, categoriaId = null, raioMetros = 100 }) {
  const { data, error } = await supabase.rpc('buscar_proximas', {
    p_lat: lat,
    p_lng: lng,
    p_categoria_id: categoriaId,
    p_raio_m: raioMetros
  });

  if (error) throw error;
  return data;
}

async function uploadFotoOcorrencia(arquivo, userId) {
  const tiposPermitidos = ['image/jpeg', 'image/png', 'image/webp'];
  if (!tiposPermitidos.includes(arquivo.type)) {
    throw new Error('Formato inválido. Use JPG, PNG ou WebP.');
  }

  if (arquivo.size > 5 * 1024 * 1024) {
    throw new Error('A imagem excede o limite de 5 MB.');
  }

  const extensao = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp' }[arquivo.type];
  const nomeUnico = `${crypto.randomUUID()}.${extensao}`;
  const caminhoArquivo = `${userId}/${nomeUnico}`;

  const { error: uploadError } = await supabase.storage
    .from('fotos-ocorrencias')
    .upload(caminhoArquivo, arquivo, {
      contentType: arquivo.type,
      upsert: false
    });

  if (uploadError) throw uploadError;

  const { data } = supabase.storage
    .from('fotos-ocorrencias')
    .getPublicUrl(caminhoArquivo);

  return {
    publicUrl: data.publicUrl,
    storagePath: caminhoArquivo
  };
}

export async function criarOcorrenciaComFoto({
  titulo,
  descricao = null,
  gravidade,
  latitude,
  longitude,
  endereco = null,
  categoriaId,
  arquivoFoto = null
}) {
  const { data: { user }, error: authError } = await supabase.auth.getUser();
  if (authError || !user) {
    throw new Error('Você precisa estar logado para registrar uma ocorrência.');
  }

  let urlFoto = null;
  let caminhoUpload = null;

  if (arquivoFoto) {
    const upload = await uploadFotoOcorrencia(arquivoFoto, user.id);
    urlFoto = upload.publicUrl;
    caminhoUpload = upload.storagePath;
  }

  try {
    const { data: ocorrenciaId, error: rpcError } = await supabase.rpc(
      'criar_ocorrencia_com_foto',
      {
        p_titulo: String(titulo || '').trim(),
        p_descricao: descricao ? String(descricao).trim() : null,
        p_gravidade: Number(gravidade),
        p_latitude: Number(latitude),
        p_longitude: Number(longitude),
        p_endereco: endereco ? String(endereco).trim() : null,
        p_categoria_id: Number(categoriaId),
        p_url_foto: urlFoto
      }
    );

    if (rpcError) throw rpcError;
    return ocorrenciaId;
  } catch (err) {
    if (caminhoUpload) {
      await supabase.storage.from('fotos-ocorrencias').remove([caminhoUpload]);
    }
    throw err;
  }
}

export async function confirmarOcorrencia(ocorrenciaId) {
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) throw new Error('Autenticação necessária.');

  const { error } = await supabase
    .from('confirmacoes_ocorrencia')
    .insert({
      ocorrencia_id: ocorrenciaId,
      usuario_id: user.id
    });

  if (error) {
    if (error.code === '23505') {
      throw new Error('Você já confirmou esta ocorrência.');
    }
    throw error;
  }
}

export async function desfazerConfirmacao(ocorrenciaId) {
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) throw new Error('Autenticação necessária.');

  const { error } = await supabase
    .from('confirmacoes_ocorrencia')
    .delete()
    .eq('ocorrencia_id', ocorrenciaId)
    .eq('usuario_id', user.id);

  if (error) throw error;
}

export async function alterarStatusOcorrencia({ ocorrenciaId, novoStatusId, observacao = null }) {
  const { error } = await supabase.rpc('mudar_status', {
    p_ocorrencia_id: ocorrenciaId,
    p_novo_status_id: novoStatusId,
    p_observacao: observacao
  });

  if (error) throw error;
}

// =====================================================================
// 4. REALTIME (BROADCAST PRIVADO)
// =====================================================================

export function inscreverMapaRealtime(aoAtualizarOcorrencia) {
  // canal privado: garante que o token da sessão atual seja usado
  try { supabase.realtime.setAuth(); } catch (e) { /* segue sem */ }
  const canal = supabase
    .channel('mapa-ocorrencias', {
      config: { private: true }
    })
    .on('broadcast', { event: 'ocorrencia_insert' }, ({ payload }) => {
      aoAtualizarOcorrencia(payload.ocorrencia_id, 'insert');
    })
    .on('broadcast', { event: 'ocorrencia_update' }, ({ payload }) => {
      aoAtualizarOcorrencia(payload.ocorrencia_id, 'update');
    })
    .on('broadcast', { event: 'confirmacao_alterada' }, ({ payload }) => {
      aoAtualizarOcorrencia(payload.ocorrencia_id, 'confirmacao');
    })
    .subscribe();

  return () => supabase.removeChannel(canal);
}

// =====================================================================
// 5. CONTA, USERNAME E FOTOS (MÚLTIPLAS, OPCIONAIS)
// =====================================================================

export const MAX_FOTOS = 3;

export async function obterSessao() {
  const { data: { session } } = await supabase.auth.getSession();
  return session;
}

// { username, tem_telefone, telefone_mascarado }
export async function minhaConta() {
  const { data, error } = await supabase.rpc('minha_conta');
  if (error) throw error;
  return data;
}

// 'ok' | 'invalido' | 'reservado' | 'em_uso'
export async function usernameDisponivel(username) {
  const { data, error } = await supabase.rpc('username_disponivel', { p_username: username });
  if (error) throw error;
  return data;
}

export async function definirUsername(username) {
  const { data, error } = await supabase.rpc('definir_username', { p_username: username });
  if (error) throw error;
  return data;
}

export async function definirTelefone(telefone) {
  const { error } = await supabase.rpc('definir_telefone', { p_telefone: telefone });
  if (error) throw error;
}

/**
 * Cria a ocorrência com até MAX_FOTOS fotos (todas opcionais).
 * Retorna { id, urls, avisos }.
 */
export async function criarOcorrenciaComFotos({
  titulo,
  descricao = null,
  gravidade,
  latitude,
  longitude,
  endereco = null,
  categoriaId,
  rua = null,
  numero = null,
  bairro = null,
  cep = null,
  arquivosFoto = []
}) {
  const { data: { user }, error: authError } = await supabase.auth.getUser();
  if (authError || !user) {
    throw new Error('Você precisa estar logado para registrar uma ocorrência.');
  }

  const arquivos = (arquivosFoto || []).slice(0, MAX_FOTOS);
  const enviados = [];

  const removerEnviados = async (lista) => {
    if (lista.length) {
      await supabase.storage.from('fotos-ocorrencias').remove(lista.map(f => f.storagePath));
    }
  };

  let ocorrenciaId;
  try {
    for (const arquivo of arquivos) {
      enviados.push(await uploadFotoOcorrencia(arquivo, user.id));
    }

    const { data, error: rpcError } = await supabase.rpc('criar_ocorrencia_com_foto', {
      p_titulo: String(titulo || '').trim(),
      p_descricao: descricao ? String(descricao).trim() : null,
      p_gravidade: Number(gravidade),
      p_latitude: Number(latitude),
      p_longitude: Number(longitude),
      p_endereco: endereco ? String(endereco).trim() : null,
      p_categoria_id: Number(categoriaId),
      p_url_foto: enviados[0]?.publicUrl ?? null,
      p_rua: rua ? String(rua).trim() : null,
      p_numero: numero ? String(numero).trim() : null,
      p_bairro: bairro ? String(bairro).trim() : null,
      p_cep: cep ? String(cep).trim() : null
    });
    if (rpcError) throw rpcError;
    ocorrenciaId = data;
  } catch (err) {
    await removerEnviados(enviados);
    throw err;
  }

  // Fotos extras: se alguma falhar, a ocorrência continua válida.
  const urls = enviados.length ? [enviados[0].publicUrl] : [];
  const avisos = [];
  for (const extra of enviados.slice(1)) {
    const { error } = await supabase.rpc('adicionar_foto_ocorrencia', {
      p_ocorrencia_id: ocorrenciaId,
      p_url_foto: extra.publicUrl
    });
    if (error) {
      await removerEnviados([extra]);
      avisos.push('Uma das fotos não pôde ser anexada.');
    } else {
      urls.push(extra.publicUrl);
    }
  }

  return { id: ocorrenciaId, urls, avisos };
}

// =====================================================================
// 6. CARGA COMPLETA PARA O SITE E MODERAÇÃO DE FOTOS
// =====================================================================

// Traz tudo que o site precisa em 3 consultas paralelas:
// ocorrências (com prioridade, autor, eh_autor, confirmei), fotos e histórico.
export async function carregarDadosSite() {
  const [oc, md, hs] = await Promise.all([
    supabase.from('vw_ocorrencias').select('*').order('criado_em', { ascending: false }),
    supabase.from('vw_midias_publicas')
      .select('id, ocorrencia_id, url_foto, enviado_em')
      .order('enviado_em', { ascending: true }),
    supabase.from('vw_historico_publico')
      .select('*')
      .order('data_atualizacao', { ascending: true })
      .order('id', { ascending: true })
  ]);
  for (const r of [oc, md, hs]) if (r.error) throw r.error;
  return { ocorrencias: oc.data, midias: md.data, historico: hs.data };
}

// Somente gestor (a função no banco confere o perfil).
export async function ocultarMidia(midiaId) {
  const { error } = await supabase.rpc('ocultar_midia', { p_midia_id: midiaId });
  if (error) throw error;
}

// Aba da gestão: indicadores e atividade recente (somente gestor; conferido no banco).
export async function carregarPainelGestao() {
  const { data, error } = await supabase.rpc('painel_gestao');
  if (error) throw error;
  return data;
}
