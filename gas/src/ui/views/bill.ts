import { h, registerView } from '../lib';

registerView({
  id: 'bill', title: 'Bill (assistant)', group: 'Tools',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
