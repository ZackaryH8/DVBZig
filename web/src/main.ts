import { mount } from 'svelte';
import '../app.css';
import App from './App.svelte';

const target = document.querySelector('#app');
if (!target) throw new Error('DVBZig application mount point was not found.');

mount(App, { target });
