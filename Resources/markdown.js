// 聊天页的 Markdown 渲染设置。对话内容来自各个 agent 的输出，不可信：
// - 原始 HTML 一律转义后显示，不进页面执行
// - 链接和图片只放行安全的地址：javascript:、data: 文档、file: 链接这些只留文字
(function (root) {
  const esc = s => String(s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  /// 地址安全就返回能写进 href / src 的写法，否则返回 null
  function safeUrl(href, images) {
    if (!href) return null;
    // 浏览器解析地址时会忽略控制字符和空白，判断协议前先去掉，免得“java\nscript:”混过去
    const probe = String(href).replace(/[\u0000-\u0020\u007f]/g, '').toLowerCase();
    let ok = /^(https?:|mailto:)/.test(probe);
    if (images) {
      // 图片还认本机文件（agent 贴的截图）和内嵌的图片数据
      ok = ok || /^file:/.test(probe) || /^data:image\//.test(probe) || /^\/[^/]/.test(probe);
    }
    if (!ok) return null;
    try { return encodeURI(href).replace(/%25/g, '%'); } catch (e) { return null; }
  }

  // 中文旁边的 ** 加粗：标准 Markdown 规定，紧挨标点的 ** 只有另一侧是空格或标点时才算数，
  // 所以「**全量（含 A）**全量」「这是**（注意）**的」都不会加粗。Antigravity 用 remark-cjk-friendly 放宽了这条：
  // 标点或另一侧是中日韩文字时也算数，中日韩标点不当标点看。这里照它判定，需要放宽的地方在 ** 和标点之间
  // 插一个看不见的私用区字符，marked 就认了；渲染完再删掉
  const MARK = '';
  const CJK = /[ᄀ-ᇿ⺀-⿿、-〿぀-ㇿ㈀-䶿一-鿿ꥠ-꥿가-퟿豈-﫿︐-︟︰-﹯＀-｠￠-￦\u{20000}-\u{3FFFD}]/u;
  const isSpace = c => c === null || /\s/u.test(c);
  const isPunct = c => c !== null && /[\p{P}\p{S}]/u.test(c);
  const isCJK = c => c !== null && CJK.test(c);
  function cjkFriendly(src) {
    if (!src.includes('*') || src.includes(MARK)) return src;
    const cs = Array.from(src);
    let out = '';
    for (let i = 0; i < cs.length; i++) {
      const c = cs[i];
      if (c === '\\') { out += c + (cs[i + 1] ?? ''); i++; continue; }
      if (c !== '*') { out += c; continue; }
      let j = i;
      while (j < cs.length && cs[j] === '*') j++;
      let k = i - 1;
      while (k >= 0 && /[︀-️]/u.test(cs[k])) k--;      // 异体字选择符看它前面的字
      const p = k >= 0 ? cs[k] : null, n = j < cs.length ? cs[j] : null;
      const near = isCJK(p) || isCJK(n);
      // 结束的 **：前面是标点、后面是文字；开始的 **：前面是文字、后面是标点。两边有一个是中日韩字符才放宽
      const before = near && isPunct(p) && !isSpace(n) && !isPunct(n);
      const after = near && isPunct(n) && !isSpace(p) && !isPunct(p);
      out += (before ? MARK : '') + cs.slice(i, j).join('') + (after ? MARK : '');
      i = j - 1;
    }
    return out;
  }

  function install(marked) {
    marked.use({
      gfm: true, breaks: true,
      hooks: {
        preprocess: cjkFriendly,
        postprocess: html => html.includes(MARK) ? html.split(MARK).join('') : html
      },
      renderer: {
        html(t) { return esc(t.raw ?? t.text ?? ''); },
        link(t) {
          const text = this.parser.parseInline(t.tokens);
          const href = safeUrl(t.href, false);
          if (href === null) return text;
          return '<a href="' + href + '"' + (t.title ? ' title="' + esc(t.title) + '"' : '') + '>' + text + '</a>';
        },
        image(t) {
          const href = safeUrl(t.href, true);
          if (href === null) return esc(t.text || '');
          return '<img src="' + href + '" alt="' + esc(t.text || '') + '"' + (t.title ? ' title="' + esc(t.title) + '"' : '') + '>';
        }
      }
    });
  }

  if (typeof module === 'object' && module.exports) module.exports = { install, safeUrl };
  else { root.esc = esc; root.installMarkdown = install; }
})(typeof globalThis !== 'undefined' ? globalThis : this);
