/* eslint-env browser */
import React from 'react';
import { jsonHeaders } from './walletTopupApi';
import { saveActiveElement, restoreFocus, focusInitial, trapTabKey } from '../../utils/modalDialog';
import './wallet-topup.css';

// Shared wallet top-up modal (Issue #58).
//
// ChatPanelApp から切り出した共通クラスコンポーネント（React 16.1 のため
// クラスコンポーネント）。ChatPanel とマイページの両方から使う。
// 文言は props.i18n（lamprey.chat.*）で受け取り、不足分は下記の日本語
// デフォルトで補う。
var DEFAULT_I18N = {
  wallet_topup_title: 'クレジットを追加',
  wallet_topup_close: '閉じる',
  wallet_current_balance: '現在の残高: ¥',
  wallet_custom_label: 'カスタム:',
  wallet_amount_placeholder: '金額を入力（円）',
  wallet_invalid_amount: '金額は100円〜10,000円の間で指定してください。',
  wallet_pay_failed: '決済に失敗しました。',
  wallet_success: '✅ 追加が完了しました！',
  wallet_processing: '処理中...',
  wallet_submit: '追加する',
  wallet_redirecting: '決済ページへ移動しています…',
  wallet_topup_unavailable_reason: '決済が未設定のため、現在チャージできません。',
};

var TOPUP_AMOUNTS = [
  { cents: 1000, label: '¥1,000' },
  { cents: 3000, label: '¥3,000' },
  { cents: 5000, label: '¥5,000' },
];

// Props:
//   i18n: {Object} lamprey.chat.* の文言辞書（不足分は DEFAULT_I18N で補完）
//   balance: {number} 現在残高（cents。モーダル内の表示専用）
//   devMode: {boolean} 開発環境の擬似決済を表示するか
//   onSuccess: {Function} dev 擬似決済の確定後に呼ばれる（balance_cents 付き）
//   onClose: {Function} モーダルを閉じる
class WalletTopupModal extends React.Component {
  constructor(props) {
    super(props);
    this.state = {
      selectedCents: 3000,
      customAmount: '',
      isProcessing: false,
      error: null,
      success: false,
    };
    this.handleSelectAmount = this.handleSelectAmount.bind(this);
    this.handleCustomChange = this.handleCustomChange.bind(this);
    this.handleSubmit = this.handleSubmit.bind(this);
    this.handleOverlayClick = this.handleOverlayClick.bind(this);
    this.handleDialogKeyDown = this.handleDialogKeyDown.bind(this);
    // モーダルのフォーカス管理（Issue #78。ChatPanelApp と共用）。
    this.dialogRef = null;
    this.closeBtnRef = null;
    this.previouslyFocused = null;
  }

  componentDidMount() {
    // 開く直前のフォーカスを覚え、閉じるボタンへ初期フォーカスする。
    this.previouslyFocused = saveActiveElement();
    focusInitial(this.dialogRef, this.closeBtnRef);
  }

  componentWillUnmount() {
    restoreFocus(this.previouslyFocused);
    this.previouslyFocused = null;
  }

  // Esc で閉じる、Tab はダイアログ内で循環させる。親の ChatPanel
  // ダイアログへ伝搬させない（Esc で両方が閉じないようにする）。
  handleDialogKeyDown(e) {
    if (e.key === 'Escape') {
      e.stopPropagation();
      this.props.onClose();
      return;
    }
    if (e.key === 'Tab') {
      e.stopPropagation();
      trapTabKey(e, this.dialogRef);
    }
  }

  t(key) {
    var dict = this.props.i18n || {};
    if (dict[key] != null) return dict[key];
    return DEFAULT_I18N[key] || key;
  }

  // 決済後に戻るページの表示言語。API の success_url / cancel_url に載せる。
  locale() {
    var lang = (document.documentElement && document.documentElement.lang) || '';
    return lang.toLowerCase().indexOf('en') === 0 ? 'en' : 'ja';
  }

  handleSelectAmount(cents) {
    this.setState({ selectedCents: cents, customAmount: '', error: null });
  }

  handleCustomChange(e) {
    var raw = e.target.value.replace(/[^0-9]/g, '');
    this.setState({ customAmount: raw, selectedCents: null, error: null });
  }

  getAmountCents() {
    if (this.state.selectedCents) return this.state.selectedCents;
    var parsed = parseInt(this.state.customAmount, 10);
    return isNaN(parsed) ? 0 : parsed;
  }

  handleSubmit() {
    var self = this;
    var amountCents = this.getAmountCents();

    if (amountCents < 100 || amountCents > 10000) {
      self.setState({ error: self.t('wallet_invalid_amount') });
      return;
    }

    self.setState({ isProcessing: true, error: null });

    // Step 1: Stripe Checkout を作る（dev 環境では擬似決済）。
    fetch('/api/v1/wallet_topup', {
      method: 'POST',
      headers: jsonHeaders(),
      body: JSON.stringify({ amount_cents: amountCents, lang: this.locale() }),
    })

      .then(function (response) {
        if (!response.ok) {
          return response.json().catch(function () { return {}; }).then(function (body) {
            var error = new Error(body.error || 'Checkout creation failed');
            // error_type ごとの文言切替のため body を持ち回す。
            error.body = body;
            throw error;
          });
        }
        return response.json();
      })
      .then(function (data) {
        // Stripe Checkout のホスト画面へ遷移する（Issue #178）。
        // 任意額チャージはすべてこの経路で、確定はサーバー側（Webhook）が行う。
        // provider の値では判定しない（固定額プラン廃止で 'stripe' 固定）。
        if (data.checkout_url) {
          self.setState({ isProcessing: false, redirecting: true });
          window.location.href = data.checkout_url;
          return null;
        }
        // Dev mode: confirm the pseudo payment directly.
        return fetch('/api/v1/wallet_topup/confirm', {
          method: 'POST',
          headers: jsonHeaders(),
          body: JSON.stringify({ payment_intent_id: data.payment_intent_id }),
        });
      })
      .then(function (response) {
        // Hosted redirect path returns null above; skip confirm in that case.
        if (!response) return null;
        if (!response.ok) {
          return response.json().catch(function () { return {}; }).then(function (body) {
            throw new Error(body.error || 'Payment confirmation failed');
          });
        }
        return response.json();
      })
      .then(function (data) {
        // Null means the hosted redirect already happened; nothing more to do.
        if (!data) return;
        self.setState({ isProcessing: false, success: true });
        if (self.props.onSuccess) self.props.onSuccess(data.balance_cents);
        setTimeout(function () { self.props.onClose(); }, 1200);
      })
      .catch(function (err) {
        var msg = err.message || self.t('wallet_pay_failed');
        if (err.body && err.body.error_type === 'amount_out_of_range') {
          msg = self.t('wallet_invalid_amount');
        }
        if (err.body && err.body.error_type === 'payment_unconfigured') {
          msg = self.t('wallet_topup_unavailable_reason');
        }
        self.setState({ isProcessing: false, error: msg });
      });
  }

  // Issue #78 R7: モーダル内のクリックを外側（ChatPanel のオーバーレイ）へ
  // 伝播させない。背景クリック時は Wallet だけを閉じ、常に伝播を止める。
  handleOverlayClick(e) {
    e.stopPropagation();
    if (e.target === e.currentTarget) this.props.onClose();
  }

  render() {
    var state = this.state;
    var self = this;

    return React.createElement('div', {
      className: 'wallet-topup-modal__overlay',
      onClick: this.handleOverlayClick,
    },
      React.createElement('div', {
        className: 'wallet-topup-modal',
        ref: function (el) { self.dialogRef = el; },
        onClick: function (e) { e.stopPropagation(); },
        onKeyDown: this.handleDialogKeyDown,
        role: 'dialog',
        tabIndex: '-1',
        'aria-modal': 'true',
        'aria-label': self.t('wallet_topup_title'),
      },
        // Header
        React.createElement('div', { className: 'wallet-topup-modal__header' },
          React.createElement('h3', { className: 'wallet-topup-modal__title' }, '💰 ' + self.t('wallet_topup_title')),
          React.createElement('button', {
            className: 'wallet-topup-modal__closeBtn',
            ref: function (el) { self.closeBtnRef = el; },
            onClick: this.props.onClose,
            'aria-label': self.t('wallet_topup_close'),
            type: 'button',
          },
            React.createElement('svg', { width: '18', height: '18', viewBox: '0 0 20 20', fill: 'none' },
              React.createElement('path', {
                d: 'M15 5L5 15M5 5l10 10',
                stroke: 'currentColor', strokeWidth: '2',
                strokeLinecap: 'round', strokeLinejoin: 'round',
              })
            )
          )
        ),

        // Current balance
        React.createElement('div', {
          style: { fontSize: '13px', color: '#999', marginBottom: '16px' }
        }, self.t('wallet_current_balance') + (this.props.balance || 0).toLocaleString()),

        // Amount choices: 任意額（100円〜10,000円）。プリセット + 自由入力。
        (function () {
          return React.createElement('div', null,
            React.createElement('div', { className: 'wallet-topup-modal__amounts' },
              TOPUP_AMOUNTS.map(function (opt) {
                return React.createElement('button', {
                  key: opt.cents,
                  className: 'wallet-topup-modal__amountBtn' + (state.selectedCents === opt.cents ? ' is-selected' : ''),
                  onClick: function () { self.handleSelectAmount(opt.cents); },
                  type: 'button',
                }, opt.label);
              })
            ),
            React.createElement('div', { className: 'wallet-topup-modal__customAmount' },
              React.createElement('span', { className: 'wallet-topup-modal__customLabel' }, self.t('wallet_custom_label')),
              React.createElement('input', {
                className: 'wallet-topup-modal__customInput',
                type: 'text',
                inputMode: 'numeric',
                placeholder: self.t('wallet_amount_placeholder'),
                value: state.customAmount,
                onChange: self.handleCustomChange,
              })
            )
          );
        })(),

        // Status messages
        state.error && React.createElement('div', { className: 'wallet-topup-modal__error', role: 'alert' }, state.error),
        // Issue #78 R9: 成功・遷移中は role=status で SR に通知する。
        state.success && React.createElement('div', { className: 'wallet-topup-modal__success', role: 'status' }, self.t('wallet_success')),
        state.redirecting && React.createElement('div', { className: 'wallet-topup-modal__success', role: 'status' }, self.t('wallet_redirecting')),

        // Submit
        React.createElement('button', {
          className: 'wallet-topup-modal__submitBtn',
          onClick: this.handleSubmit,
          disabled: state.isProcessing || state.success || this.getAmountCents() < 100,
          type: 'button',
        },
          state.isProcessing
            ? React.createElement('span', null,
                React.createElement('span', { className: 'wallet-topup-modal__spinner' }),
                self.t('wallet_processing')
              )
            : self.t('wallet_submit')
        )
      )
    );
  }
}

export default WalletTopupModal;
