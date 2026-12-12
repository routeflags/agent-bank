/* eslint-env node */
const path = require('path');
const mixins = require('postcss-mixins');
const customMedia = require('postcss-custom-media');
const presetEnv = require('postcss-preset-env');
const mediaQueries = require('./app/assets/styles/media-queries');

// postcss-custom-media no longer accepts the media queries as JS definitions
// (the old `extensions` option), and every CSS file is processed on its own by
// css-loader. Emit the `@custom-media` declarations of media-queries.js into
// each file, so they get expanded. postcss-custom-media removes them from the
// output again (no `preserve`).
const defineCustomMedia = () => ({
  postcssPlugin: 'lamprey-define-custom-media',
  Once(root, { postcss }) {
    Object.keys(mediaQueries).forEach((name) => {
      root.prepend(postcss.atRule({
        name: 'custom-media',
        params: `${name} ${mediaQueries[name]}`,
      }));
    });
  },
});
defineCustomMedia.postcss = true;

// Replaces postcss-cssnext (deprecated): preset-env carries the same
// transforms (nesting, colour functions, autoprefixer, …). Custom media and
// custom properties are handled here instead of by preset-env.
module.exports = {
  plugins: [
    defineCustomMedia(),
    mixins({ mixinsFiles: path.join(__dirname, 'app/assets/styles/mixins.css') }),
    customMedia(),
    presetEnv({
      stage: 2,
      features: {
        'custom-media-queries': false,
        'custom-properties': false,
        'nesting-rules': true,
      },
    }),
  ],
};

