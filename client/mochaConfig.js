import { storiesOf, action, linkTo, specs } from './.storybook/mockApi';
import { expect } from 'chai';
import { initialize as initializeI18n } from './app/utils/i18n';

global.storybookFacade = { storiesOf, action, linkTo, specs, expect };

const { JSDOM } = require('jsdom');

// Components that touch the DOM at import time (react-dates, i18n) need these
// globals before they are required.
const { window } = new JSDOM('<!doctype html><html><body></body></html>', {
  url: 'http://localhost',
});
global.document = window.document;

global.window = global.document.defaultView;
Object.keys(global.document.defaultView).forEach((property) => {
  if (typeof global[property] === 'undefined') {
    global[property] = global.document.defaultView[property];
  }
});

// Node 21+ exposes `navigator` as a getter on the global object, so it has to
// be redefined rather than assigned.
Object.defineProperty(global, 'navigator', {
  value: global.window.navigator,
  configurable: true,
  writable: true,
});

const localeInfo = { ident: 'en', name: 'English', language: 'en', region: 'US' };
initializeI18n('en', 'en', 'development', localeInfo);
