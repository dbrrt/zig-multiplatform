export const home = import.meta.env.BASE_URL.replace(/\/?$/, '/');
export const repo = 'https://github.com/dbrrt/zig-multiplatform';

/** A documentation page. The docs are published beside this page, at docs/. */
export const docs = (page = '', anchor = '') => `${home}docs/${page && `${page}/`}${anchor && `#${anchor}`}`;
