/* 组装官网 index.html：拼接片段 + 注入 I18N 字典 */
var fs = require('fs');
var dir = __dirname;
var out = dir + '/../index.html';

var parts = ['01_head.html','02_css_blocks.html','03_body_hero.html','04_body_rest.html','05_js_i18n.html','06_js_core.html'];
var html = parts.map(function(p){ return fs.readFileSync(dir + '/' + p, 'utf8'); }).join('');

/* 语言包 */
var extra = JSON.parse(fs.readFileSync(dir + '/i18n_extra_zh.json', 'utf8'));
var langs = ['zh','en','ja','ko','de','fr','es','pt','ru','it'];
var dict = {};
langs.forEach(function(code){
  var base = JSON.parse(fs.readFileSync(dir + '/i18n_' + code + '.json', 'utf8'));
  var merged = {};
  Object.keys(base).forEach(function(k){ merged[k] = base[k]; });
  Object.keys(extra).forEach(function(k){
    if(code === 'zh') merged[k] = extra[k];
    else if(extra[k] !== undefined) merged[k] = (base[k] !== undefined ? base[k] : extra[k]);
  });
  dict[code] = merged;
});

/* 完整性：每种语言必须覆盖页面上出现的所有键 */
var keyList = fs.readFileSync(dir + '/keys.txt', 'utf8').trim().split('\n');
var needed = keyList.concat(Object.keys(extra));
var problems = [];
langs.forEach(function(code){
  var missing = needed.filter(function(k){ return dict[code][k] === undefined; });
  if(missing.length) problems.push(code + ' missing ' + missing.length + ': ' + missing.slice(0,8).join(','));
});
if(problems.length){ console.log('!! INCOMPLETE\n' + problems.join('\n')); process.exit(1); }

var body = 'var I18N = ' + JSON.stringify(dict, null, 0) + ';';
if(!/\/\*__I18N__\*\//.test(html)){ console.log('!! no I18N placeholder'); process.exit(1); }
html = html.replace('/*__I18N__*/', body);

fs.writeFileSync(out, html);

/* 交付前门禁 */
var u = (html.match(/\uFFFD/g) || []).length;
console.log('written', out, '| bytes', Buffer.byteLength(html), '| lines', html.split('\n').length);
console.log('U+FFFD:', u);
console.log('langs:', langs.map(function(c){ return c + '(' + Object.keys(dict[c]).length + ')'; }).join(' '));
var js = html.match(/<script>([\s\S]*?)<\/script>/);
fs.writeFileSync(dir + '/_check.js', js ? js[1] : '');
console.log('script extracted:', !!js, js ? js[1].length : 0);
