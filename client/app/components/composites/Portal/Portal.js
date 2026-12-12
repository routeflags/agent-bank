/*
  # Portal

  Portal is a React component that is rendered outside the current
  render tree. It takes a parent element and children as props and
  creates a container element with the given children. This container
  element is then rendered to the given parent element. The children
  should be a single element.

  ## Example:

  const Modal = (props) => r(Portal, {
    parentElement: document.body,
  }, div({
    style: {
      position: 'absolute',
      top: 0,
      right: 0,
      bottom: 0,
      left: 0,
    },
  }, props.children));

*/

import { Component } from 'react';
import PropTypes from 'prop-types';
import { createRoot } from 'react-dom/client';

import css from './Portal.css';

class Portal extends Component {
  componentDidMount() {
    this.element = document.createElement('div');
    this.element.className = css.root;
    this.props.parentElement.appendChild(this.element);

    // React 18 renders through a root instead of ReactDOM.render(). The root
    // owns the detached element until componentWillUnmount() unmounts it.
    this.root = createRoot(this.element);
    this.componentDidUpdate();
  }
  componentDidUpdate() {
    this.root.render(this.props.children);
  }
  componentWillUnmount() {
    this.root.unmount();
    this.props.parentElement.removeChild(this.element);
  }
  render() {
    return null;
  }
}

Portal.propTypes = {
  parentElement: PropTypes.object.isRequired, // eslint-disable-line react/forbid-prop-types
  children: PropTypes.node,
};

export default Portal;
