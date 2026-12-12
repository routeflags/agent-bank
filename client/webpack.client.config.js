/* eslint-env node */

// const webpack = require('webpack');
const MiniCssExtractPlugin = require('mini-css-extract-plugin');
const config = require('./webpack.client.base.config');
const devBuild = process.env.NODE_ENV !== 'production';

const { replacePercentChar } = require('./webpackConfigUtil');
const assetHostEnv = typeof process.env.asset_host === 'string' ? `&asset_host=${process.env.asset_host}` : '';
const assetHost = replacePercentChar(assetHostEnv);

config.output = {
  filename: '[name]-bundle.js',
  path: `${__dirname}/../app/assets/webpack`,
  publicPath: '/assets/',
};

config.module = config.module || {};
config.module.rules = config.module.rules || [];

// react-on-rails' client entry imports `react-dom/server` for prerendering.
// Every react_component call in this app passes prerender: false, so the
// server renderer (~490 kB of source in React 18) is dead weight in the
// browser bundles. The server bundle (webpack.server.config.js) keeps the
// real module.
config.resolve.alias = Object.assign({}, config.resolve.alias, {
  'react-dom/server': false,
});
config.module.rules.push(
  {
    test: /\.js$/,
    loader: 'babel-loader',
    exclude: [/node_modules/],
  },
  {
    test: /\.css$/,
    oneOf: [
      {
        // ChatPanel uses raw BEM classNames in JS — keep its CSS global
        include: [
          `${__dirname}/app/components/ChatPanel/chatPanel.css`,
          `${__dirname}/app/components/ChatPanel/wallet-topup.css`,
        ],
        use: [
          { loader: MiniCssExtractPlugin.loader },
          { loader: 'css-loader', options: { modules: false } },
          { loader: 'postcss-loader' },
        ],
      },
      {
        use: [
          { loader: MiniCssExtractPlugin.loader },
          {
            loader: 'css-loader',
            options: {
              modules: {
                mode: 'local',
                localIdentName: '[name]__[local]__[hash:base64:5]',

                // Components import the class map as `import css from
                // './X.css'`; without the default export (css-loader >= 5
                // default) every `css.foo` would be undefined.
                namedExport: false,
              },
            },
          },
          { loader: 'postcss-loader' },
        ],
      },
    ],
  },
  {
    test: /\.scss$/,
    use: ['style-loader', 'css-loader', 'sass-loader'],
  },
  {
    test: require.resolve('react'),
    use: [
      {
        loader: 'imports-loader',
        options: {
          imports: [
            'react react',
          ],
        },
      },
    ],
  },
  {
    test: /\.(woff2?)$/,
    loader: 'url-loader',
    options: {
      limit: 10000,
    },
  },
  {
    test: /\.(ttf|eot)$/,
    loader: 'file-loader',
  },
  {
    test: /\.(jpe?g|png|gif|ico)$/,
    loader: 'file-loader',
    options: {
      limit: 10000,
      name: `[name]-[hash].[ext]${assetHost}`,
    },
  },
  {
    test: /\.svg$/,
    loader: 'raw-loader',
  }
);

config.plugins.push(
  new MiniCssExtractPlugin({
    // Options similar to the same options in webpackOptions.output
    // both options are optional
    // chunkFilename: '[id].css',
    filename: '[name]-bundle.css',
  })
);

if (devBuild) {
  console.log('Webpack dev build for Rails'); // eslint-disable-line no-console
  config.devtool = 'eval-source-map';
} else {
  console.log('Webpack production build for Rails'); // eslint-disable-line no-console
  // Production bundles are minified (base config keeps minimize:false for dev runs)
  config.optimization = config.optimization || {};
  config.optimization.minimize = true;
}

module.exports = config;
