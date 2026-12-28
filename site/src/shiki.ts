// The code colours of every panel. Same background as --code in site.css.
const token = (scope: string[], foreground: string) => ({ scope, settings: { foreground } });

export const theme = {
  name: 'zmp',
  type: 'dark' as const,
  colors: { 'editor.background': '#0a0f1f', 'editor.foreground': '#eef2fa' },
  settings: [
    { settings: { background: '#0a0f1f', foreground: '#eef2fa' } },
    token(['comment', 'punctuation.definition.comment'], '#9fb0d0'),
    token(['keyword', 'storage', 'support.function.builtin.zig'], '#ffc629'),
    token(['string', 'constant.numeric', 'constant.language'], '#8fe0c0'),
    token(['entity.name.type', 'support.type', 'storage.type.primitive', 'entity.name.class'], '#a9c7ff'),
    token(['keyword.operator', 'punctuation'], '#c3cee4'),
  ],
};
