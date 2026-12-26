import React from 'react';
import ReactDOM from 'react-dom/client';
import { App } from './App';
import { ErrorBoundary } from './components/ErrorBoundary';
import './styles/studio.css';

ReactDOM.createRoot(document.getElementById('root')!).render(
  <React.StrictMode>
    <ErrorBoundary
      title="Glow Music 界面发生意外错误"
      description="点击下方按钮重新挂载界面；若问题反复出现，可检查显卡驱动或本地桥接服务状态。"
    >
      <App />
    </ErrorBoundary>
  </React.StrictMode>
);
