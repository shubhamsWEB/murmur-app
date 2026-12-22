// The chat models Murmur Cloud passes on, each at its own price (Sarvam's Token Factory, December 2026, in rupees per
// million tokens; docs.sarvam.ai/api/token-factory). Only these: the allowance is counted at these prices, so a model
// missing here would be free. The first is the default.
//
// Chosen by running Murmur's own command prompt on each (18 Dec 2026): GLM 5.3 Flash was the most careful (it acted
// on the right element every time and ignored text on the page that tried to give it orders), Gemma 4 close behind,
// DeepSeek V4.1 Flash wrote the best answers but skipped part of one task, and Sarvam 105B marked the wrong element.

// Kimi K3.1 Pro (₹200 / 20 / 950) and DeepSeek V4 Pro (₹115 / 4 / 350) are Provisioned Throughput models: the key's
// organisation has to be enabled for them by Sarvam first. Once it is, add them here and the apps' router uses them
// for the biggest tasks.
export const MODELS = [
  {
    id: "glm5.3-flash",
    name: "GLM 5.3 Flash",
    note: "Careful and quick. The default.",
    price: { input: 13.5, cached: 2.5, output: 45 },
    // Always thinks: "none" is refused, so the least it takes is "low".
    reasoning: { off: "low", efforts: ["low", "high", "max"], thinks: true },
  },
  {
    id: "gemma4",
    name: "Gemma 4 31B",
    note: "Fast, by Google.",
    price: { input: 35, cached: 10, output: 90 },
    // Doesn't think unless asked, and takes no reasoning setting.
    reasoning: { off: null, efforts: [] },
  },
  {
    id: "deepseekv4.1-flash-1214",
    name: "DeepSeek V4.1 Flash",
    note: "Writes the fullest answers.",
    price: { input: 14, cached: 0.25, output: 55 },
    reasoning: { off: "none", efforts: ["none", "low", "high", "max"] },
  },
  {
    // The full GLM 5.3: built for long, many-step agent work, at about nine times Flash's output price. The router
    // sends big tasks here. Text in, text out.
    id: "glm5.3",
    name: "GLM 5.3",
    note: "The big one, for long and tricky tasks.",
    price: { input: 126, cached: 20, output: 390 },
    reasoning: { off: "low", efforts: ["low", "high", "max"], thinks: true },
  },
  {
    id: "sarvam-105b",
    name: "Sarvam 105B",
    note: "Sarvam's own, strongest in Indian languages.",
    price: { input: 10, cached: 0.25, output: 25 },
    reasoning: { off: "none", efforts: ["none", "low", "medium", "high"] },
  },
  {
    // Not offered in the apps; kept so a request naming it still works.
    id: "sarvam-105b-conversations",
    name: "Sarvam 105B Conversations",
    note: "",
    hidden: true,
    price: { input: 10, cached: 0.25, output: 25 },
    reasoning: { off: null, efforts: [] },
  },
];

// A request that names no model, or one not listed, gets this one.
export const DEFAULT_MODEL = MODELS[0].id;

// Apps before 1.10.2 always asked for Sarvam 105B (it was the only one); they now get the default. An app that lets
// its user choose says so with this header, and its choice is kept.
export const CHOSEN_HEADER = "x-murmur-model";

export function modelFor(id, chosen) {
  const found = MODELS.find((m) => m.id === id);
  if (!found) return MODELS[0];
  if (found.id === "sarvam-105b" && !chosen) return MODELS[0];
  return found;
}

// Paise per token: rupees per million tokens × 100 paise / 1,000,000.
export function modelRates(model, base) {
  return {
    ...base,
    inputPerToken: model.price.input / 10_000,
    cachedPerToken: model.price.cached / 10_000,
    outputPerToken: model.price.output / 10_000,
  };
}

// The request's reasoning setting as this model takes it. "none" (what the apps ask for, to be quick) becomes the
// least the model takes; a model with no setting gets none.
export function reasoningFor(model, asked) {
  if (model.reasoning.off === null) return undefined;
  return model.reasoning.efforts.includes(asked) ? asked : model.reasoning.off;
}

// Room for a model that always thinks: its thinking counts against max_tokens, so the reply still has what was asked.
export const THINKING_ROOM = 1024;

// What GET /models answers: the models the apps can offer, in order, with the default first.
export function catalogue() {
  return {
    default: DEFAULT_MODEL,
    models: MODELS.filter((m) => !m.hidden).map((m) => ({ id: m.id, name: m.name, note: m.note, price: m.price })),
  };
}
