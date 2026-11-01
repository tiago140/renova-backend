// Dicionário de marcas da vistoria (gerado de docs/DICIONARIO_MARCAS.json, versão 0.5): só as categorias que exigem marca.
// Reconhece a marca só com evidência no texto. Não presume marca pelo modelo ou pelo tipo do aparelho.
// Situações: ok (conhecida), ambigua_so_com_evidencia (nome comum: só com "marca", "fabricante" ou "etiqueta" antes).
// Lojas não entram: varejo não é a marca do aparelho.

export type Situacao = "ok" | "ambigua_so_com_evidencia" | "verificar";
export type MarcaDicionario = { nome: string; aliases: string[]; categorias: string[]; situacao: Situacao };

export const MARCAS: MarcaDicionario[] = [
  {"nome":"Acer","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Agratto","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Aliseu","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Amelco","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"AOC","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Arge","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Ariston","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Arno","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Astra","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"ASUS","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Atlas","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Beko","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Black+Decker","aliases":["Black & Decker","Black Decker","Black and Decker"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Bosch","aliases":[],"categorias":["Ar-condicionado e ventilação","Chuveiros e aquecedores","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Bose","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Brastemp","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Britânia","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Brother","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Cadence","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Candy","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Canon","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Cardal","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Carrier","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"CCE","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Colormaq","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Comfee","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Consul","aliases":["Cônsul"],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Continental","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Corona","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Cuisinart","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Cuisine","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Cumulus","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"D-Link","aliases":["D Link","DLink"],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Daewoo","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Dahua","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Daikin","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Dako","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Deca","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Dell","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Delta","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Docol","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Dolce Gusto","aliases":["Nescafé Dolce Gusto"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Electrolux","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Elettromec","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Elgin","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Elsys","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Enerbras","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"EOS","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Epson","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Esmaltec","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Fabrimar","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Fame","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Fani","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Fischer","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Fogatti","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Fontaine","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Franke","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Frigidaire","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Fujitsu","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Garen","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"GE","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Gorenje","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Gradiente","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Gree","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Haier","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Harman","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Harman Kardon","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"HDL","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Heliotek","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Hikvision","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Hisense","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Hitachi","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Hotpoint","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"HP","aliases":["Hewlett-Packard"],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"HQ","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Huawei","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Hunter","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Hydra","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Inova","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Intelbras","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Ipec","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Itatiaia","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"JBL","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Karcher","aliases":["Kärcher"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"KDT","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"KitchenAid","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Komeco","aliases":[],"categorias":["Ar-condicionado e ventilação","Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Latina","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Lenovo","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Lenoxx","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"LG","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Logitech","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Loren Sid","aliases":["Lorensid"],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Lorenzetti","aliases":["Lorenzeti"],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Mabe","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Mallory","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Marshall","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Meber","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Midea","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Mitsubishi Electric","aliases":["Mitsubishi"],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Mondial","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Motoppar","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Mueller","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Multilaser","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Nespresso","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Newmaq","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Nice","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Orbis","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Oster","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Pado","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Panasonic","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Papaiz","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Peccinin","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Perflex","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Philco","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Philips","aliases":["Philips Walita","Phillips","Walita"],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Philips Walita","aliases":["Walita"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Pioneer","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Positivo","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Positron","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"PPA","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Praxis","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Qualitas","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Rheem","aliases":[],"categorias":["Ar-condicionado e ventilação","Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Rinnai","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Rossi","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Samsung","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Semp","aliases":["Semp Toshiba","Semp TCL"],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Sharp","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Siemens","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Sintex","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Smeg","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Soletrol","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Solis","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Sony","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Spirit","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Springer","aliases":["Springer Midea"],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Stam","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Suggar","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"TCL","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Tecnogás","aliases":["Tecnogas"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Tenda","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Thermosystem","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
  {"nome":"Toshiba","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"TP-Link","aliases":["TP Link","TPLink"],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Tramontina","aliases":["Tramontina Eletrik"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Trane","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Tron","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Três Corações","aliases":["Tres Coracoes"],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Ubiquiti","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Venax","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Venti-Delta","aliases":["Venti Delta","Ventidelta"],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Ventisol","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"WAP","aliases":[],"categorias":["Ar-condicionado e ventilação","Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Westinghouse","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ok"},
  {"nome":"Whirlpool","aliases":[],"categorias":["Eletrodomésticos e linha branca"],"situacao":"ok"},
  {"nome":"Xiaomi","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"Yale","aliases":[],"categorias":["Eletrodomésticos e linha branca","Segurança e comunicação"],"situacao":"ok"},
  {"nome":"Yamaha","aliases":[],"categorias":["Eletrodomésticos e linha branca","TVs e eletrônicos"],"situacao":"ok"},
  {"nome":"York","aliases":[],"categorias":["Ar-condicionado e ventilação"],"situacao":"ambigua_so_com_evidencia"},
  {"nome":"Zagonel","aliases":[],"categorias":["Chuveiros e aquecedores"],"situacao":"ok"},
];

/** Categorias do molde que exigem marca (aparelhos e elétricos). */
export const CATEGORIAS_COM_MARCA_OBRIGATORIA = ["Chuveiros e aquecedores", "Eletrodomésticos e linha branca", "Ar-condicionado e ventilação"];

/** Nome do item -> ficha do app (mesma regra de app/lib/dominio/fichas.dart fichaPara): nome exato em "aplica";
 *  senão a palavra mais longa de "palavras" contida no nome. Gerado de app/assets/fichas_itens.json. */
const FICHAS_NOMES: [string, string[], string[]][] = [["teto",["Teto","Tetos","Forro","Cobertura","Laje"],["teto","forro","cobertura","laje","sanca"]],["parede",["Paredes","Parede","Paredes externas","Muro","Muros","Fachada"],["parede","muro","fachada"]],["porta",["Porta","Portas","Porta de entrada","Porta de correr"],["porta"]],["janela",["Janela","Janelas","Vitrô","Basculante"],["janela","vitro","basculante"]],["piso",["Piso","Pisos","Piso externo","Piso/Rodapés","Calçada","Vaga","Garagem","Deck"],["piso","calcada","vaga","deck","contrapiso"]],["portao",["Portão","Portões","Portão social","Portão de garagem","Portão da garagem"],["portao"]],["planejado",["Planejados","Planejado","Armário","Armários","Armário embutido","Guarda-roupa","Guarda-roupas","Closet","Rack","Painel de TV","Espelheira","Estante","Aéreo","Armário aéreo","Sapateira","Cabeceira","Home theater"],["planejad","armario","guarda-roupa","guarda roupa","closet","rack","painel","espelheira","estante","sapateira","cabeceira","nicho","aereo","home theater","roupeiro"]],["pia_gabinete",["Pia e gabinete","Pia / Gabinete","Pia","Gabinete","Bancada","Cuba","Lavatório"],["pia","gabinete","bancada","cuba","lavatorio"]],["box",["Box","Box do banheiro","Box de vidro"],["box"]],["vaso",["Vaso sanitário","Vaso","Bacia sanitária","Sanitário"],["vaso","bacia","sanitario"]],["chuveiro",["Chuveiro","Ducha"],["chuveiro","ducha"]],["acessorios_banheiro",["Acessórios","Acessórios do banheiro","Metais","Metais e acessórios"],["acessorio","metais","toalheiro","saboneteira","porta-papel"]],["banheira",["Banheira","Hidromassagem","Ofurô","Spa"],["banheira","hidromassagem","ofuro","spa"]],["piscina",["Piscina","Piscinas","Motor e filtro","Casa de máquinas"],["piscina","motor e filtro","casa de maquinas"]],["eletrodomestico",["Eletrodomésticos","Eletrodoméstico","Geladeira","Fogão","Cooktop","Forno de embutir","Máquina de lavar","Micro-ondas","Coifa","Depurador","Lava-louças","Televisão","TV","Motor do portão","Interfone externo","Interfone","Freezer","Adega","Frigobar","Purificador"],["eletrodomestico","geladeira","fogao","cooktop","forno","maquina de lavar","lava-loucas","micro-ondas","microondas","coifa","depurador","televisao","freezer","frigobar","adega","motor","interfone","purificador","exaustor"]],["moveis",["Móveis","Móvel","Mesas e cadeiras","Sofá","Cama","Mesa","Cadeiras","Mobília"],["movel","moveis","mesa","cadeira","sofa","cama","poltrona","mobilia","comoda","criado"]],["utensilios",["Utensílios domésticos","Utensílios","Louças","Enxoval"],["utensilio","loucas","enxoval","talheres","panelas"]],["ar_condicionado",["Ar-condicionado","Ar condicionado","Split"],["ar-condicionado","ar condicionado","split"]],["luminaria",["Iluminação","Iluminação externa","Iluminação da piscina","Luminárias","Luminária","Lustre","Lâmpadas"],["iluminacao","luminaria","lustre","lampada","spot","plafon","pendente","arandela","refletor"]],["cortina_persiana",["Persiana","Persianas","Cortinas","Cortina","Cortina de vidro","Toldo"],["persiana","cortina","toldo","rolo"]],["guarda_corpo",["Corrimão e guarda-corpo","Guarda-corpo","Corrimão","Gradil","Grade","Tela de proteção","Cerca"],["guarda-corpo","guarda corpo","corrimao","gradil","grade","tela de protecao","cerca","alambrado"]],["churrasqueira",["Churrasqueira","Churrasqueiras","Forno de pizza","Área gourmet"],["churrasqueira","forno de pizza","parrilla"]],["tanque",["Tanque","Tanque de lavar"],["tanque"]],["aquecedor",["Aquecedor","Aquecimento","Boiler","Aquecedor a gás"],["aquecedor","aquecimento","boiler"]],["jardim",["Jardim","Gramado e canteiros","Gramado","Canteiros","Plantas ornamentais","Quintal"],["jardim","gramado","canteiro","planta","quintal","horta"]],["medidores",["Hidrômetro","Padrão de energia","Medidores","Relógio de luz","Medidor de gás","Quadro de energia"],["hidrometro","padrao de energia","medidor","relogio","quadro de energia"]],["chaves",["Chaves","Controles","Chaves e controles","Quantidade"],["chave","controle","tag","chaveiro"]],["generica",[],[]]];

function chave(s: string): string {
  return s.toLowerCase().trim().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/\s+/g, " ");
}

const PALAVRAS = FICHAS_NOMES.flatMap(([id, , ps]) => ps.map((p) => [chave(p), id] as [string, string]))
  .sort((a, b) => b[0].length - a[0].length);

export function fichaDoNome(nomeItem: string): string {
  const n = chave((nomeItem || "").replace(/\s+\d+$/, ""));
  if (!n) return "generica";
  for (const [id, aplica] of FICHAS_NOMES) if (aplica.some((a) => chave(a) === n)) return id;
  for (const [p, id] of PALAVRAS) if (n.includes(p)) return id;
  return "generica";
}

/** Ficha do app -> categoria do dicionário. */
export const CATEGORIA_DA_FICHA: Record<string, string> = {
  chuveiro: "Chuveiros e aquecedores",
  aquecedor: "Chuveiros e aquecedores",
  eletrodomestico: "Eletrodomésticos e linha branca",
  ar_condicionado: "Ar-condicionado e ventilação",
};

const PALAVRAS_DE_EVIDENCIA = ["marca", "fabricante", "etiqueta", "fabricado por", "modelo"];

/** Minúsculas, sem acento, espaços normalizados; "&" e "+" viram espaço. */
export function normalizarTexto(s: string): string {
  return ` ${s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[&+]/g, " ").replace(/[^a-z0-9.\- ]/g, " ").replace(/\s+/g, " ").trim()} `;
}

/** Procura marcas da categoria no texto. Devolve a primeira, com a forma oficial e a grafia encontrada. */
export function acharMarca(texto: string, categoria: string): { nome: string; marca_original: string; situacao: Situacao } | null {
  const t = normalizarTexto(texto || "");
  if (!t.trim()) return null;
  for (const m of MARCAS) {
    if (!m.categorias.includes(categoria)) continue;
    for (const alvo of [m.nome, ...m.aliases]) {
      const a = normalizarTexto(alvo).trim();
      if (!a) continue;
      const idx = t.indexOf(` ${a} `);
      if (idx < 0) continue;
      if (m.situacao === "ok") return { nome: m.nome, marca_original: alvo, situacao: m.situacao };
      // ambígua: só conta com palavra de evidência logo antes do nome
      const antes = t.slice(0, idx).trim().split(" ").slice(-3).join(" ");
      if (PALAVRAS_DE_EVIDENCIA.some((p) => antes.includes(p))) return { nome: m.nome, marca_original: alvo, situacao: m.situacao };
    }
  }
  return null;
}

/** Falta marca obrigatória? (categoria exige marca e nenhuma foi reconhecida no texto) */
export function faltaMarca(categoria: string, texto: string): boolean {
  if (!CATEGORIAS_COM_MARCA_OBRIGATORIA.includes(categoria)) return false;
  return acharMarca(texto, categoria) === null;
}
