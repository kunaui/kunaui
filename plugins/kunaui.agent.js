// 只管理 AI 网关，断开后由 Magpie 还原原值。
export const agent = {
  id: "kunaui",
  name: "Kunaui",
  icon: "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNTYgMjU2IiB3aWR0aD0iMjU2IiBoZWlnaHQ9IjI1NiI+CiAgPHRpdGxlPkt1bmF1aTwvdGl0bGU+CiAgPGRlZnM+CiAgICA8bGluZWFyR3JhZGllbnQgaWQ9ImJsdWUiIHgxPSIwLjIiIHkxPSIwIiB4Mj0iMC43NSIgeTI9IjEiPgogICAgICA8c3RvcCBzdG9wLWNvbG9yPSIjNTg5N2ZmIi8+CiAgICAgIDxzdG9wIG9mZnNldD0iMSIgc3RvcC1jb2xvcj0iIzQxNDVkYiIvPgogICAgPC9saW5lYXJHcmFkaWVudD4KICA8L2RlZnM+CiAgPHBhdGggZD0iTTYxIDM0VjIyMk0xOTMgMzRMNjEgMTU3TTExNiAxMDZMMTk5IDIyMiIgZmlsbD0ibm9uZSIgc3Ryb2tlPSJ1cmwoI2JsdWUpIiBzdHJva2Utd2lkdGg9IjQ4IiBzdHJva2UtbGluZWNhcD0icm91bmQiIHN0cm9rZS1saW5lam9pbj0icm91bmQiLz4KPC9zdmc+Cg==",
  bin: "kunaui",
  config: "~/.config/kunaui/magpie.json",
  model: "model",
  ua: ["kunaui"],
}

export function connect({ gateway, model }) {
  const endpoints = model && model.native_endpoints
  const responses = Array.isArray(endpoints) && endpoints.includes("/v1/responses")
  return {
    endpoint: gateway.v1.replace(/\/+$/, "") + (responses ? "/responses" : "/chat/completions"),
    apiKey: gateway.key,
    managed: true,
  }
}
