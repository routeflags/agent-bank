/* eslint-disable react/no-set-state  */

import { Children, Component, cloneElement, createRef } from 'react';
import PropTypes from 'prop-types';
import { CSSTransition } from 'react-transition-group';
import r from 'r-dom';

import css from './SideWinder.css';

// SideWinderTransition drives the open/close animation of the side menu.
//
// The animation itself lives in SideWinder.css as state classes on <body>
// (`transitionVisible` / `transitionOpen` / `transitionEntering` /
// `transitionLeaving`), so that the CSS can also reach the overlay and the
// page content pushed aside by the menu. react-transition-group only decides
// when the menu element must be mounted and unmounted; its lifecycle callbacks
// are translated into those body classes.
//
// See: https://reactcommunity.org/react-transition-group/css-transition
class SideWinderTransition extends Component {
  constructor(props) {
    super(props);

    this.nodeRef = createRef();
    this.handleEnter = this.handleEnter.bind(this);
    this.handleEntered = this.handleEntered.bind(this);
    this.handleExit = this.handleExit.bind(this);
    this.handleExited = this.handleExited.bind(this);
  }
  componentWillUnmount() {
    this.clearBodyClasses();
  }
  clearBodyClasses() {
    document.body.classList.remove(
      css.transitionVisible,
      css.transitionOpen,
      css.transitionEntering,
      css.transitionLeaving,
    );
  }
  handleEnter() {
    document.body.classList.add(
      css.transitionVisible,
      css.transitionOpen,
      css.transitionEntering,
    );
  }
  handleEntered() {
    document.body.classList.remove(css.transitionEntering);
  }
  handleExit() {
    document.body.classList.remove(css.transitionOpen);
    document.body.classList.add(css.transitionLeaving);
  }
  handleExited() {
    this.clearBodyClasses();
  }
  render() {
    // CSSTransition needs a ref to the element it animates; the element itself
    // is created by the caller (SideWinder), so clone it to attach the ref.
    const element = cloneElement(Children.only(this.props.children), {
      ref: this.nodeRef,
    });

    return r(CSSTransition, {
      in: this.props.in,
      timeout: {
        enter: this.props.enterTimeout,
        exit: this.props.leaveTimeout,
      },
      classNames: {
        enter: css.transitionEntering,
        enterActive: css.transitionEntering,
        exit: css.transitionLeaving,
        exitActive: css.transitionLeaving,
      },
      mountOnEnter: true,
      unmountOnExit: true,
      nodeRef: this.nodeRef,
      onEnter: this.handleEnter,
      onEntered: this.handleEntered,
      onExit: this.handleExit,
      onExited: this.handleExited,
    }, element);
  }
}

SideWinderTransition.propTypes = {
  in: PropTypes.bool.isRequired,
  enterTimeout: PropTypes.number.isRequired,
  leaveTimeout: PropTypes.number.isRequired,
  children: PropTypes.any, // eslint-disable-line react/forbid-prop-types
};

export default SideWinderTransition;
