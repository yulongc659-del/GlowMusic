import React from 'react';

interface ErrorBoundaryProps {
  children: React.ReactNode;
  title?: string;
  description?: string;
  resetKey?: string | number;
  onRetry?: () => void;
  compact?: boolean;
}

interface ErrorBoundaryState {
  hasError: boolean;
  message: string;
}

export class ErrorBoundary extends React.Component<ErrorBoundaryProps, ErrorBoundaryState> {
  public state: ErrorBoundaryState = {
    hasError: false,
    message: '',
  };

  public static getDerivedStateFromError(error: unknown): ErrorBoundaryState {
    const message =
      error instanceof Error
        ? error.message
        : typeof error === 'string'
          ? error
          : '页面渲染出现异常';
    return { hasError: true, message };
  }

  public componentDidCatch(error: unknown, info: React.ErrorInfo): void {
    console.error('[ErrorBoundary] Caught render error:', error, info?.componentStack);
  }

  public componentDidUpdate(prevProps: ErrorBoundaryProps): void {
    if (this.state.hasError && prevProps.resetKey !== this.props.resetKey) {
      this.setState({ hasError: false, message: '' });
    }
  }

  private handleReset = (): void => {
    this.setState({ hasError: false, message: '' });
    this.props.onRetry?.();
  };

  public render(): React.ReactNode {
    if (!this.state.hasError) {
      return this.props.children;
    }

    const title = this.props.title || '页面渲染遇到异常';
    const description =
      this.props.description ||
      this.state.message ||
      '该区域暂时无法显示，音频播放和其他页面不受影响。';

    return (
      <div
        role="alert"
        style={{
          display: 'flex',
          flexDirection: 'column',
          alignItems: 'center',
          justifyContent: 'center',
          gap: 12,
          padding: this.props.compact ? '32px 24px' : '64px 28px',
          minHeight: this.props.compact ? 220 : '100vh',
          width: '100%',
          boxSizing: 'border-box',
          textAlign: 'center',
          color: this.props.compact ? 'inherit' : '#1c1c1e',
          background: this.props.compact ? 'transparent' : '#ffffff',
        }}
      >
        <div style={{ fontSize: 17, fontWeight: 700 }}>{title}</div>
        <div
          style={{
            fontSize: 13,
            opacity: 0.72,
            maxWidth: 440,
            lineHeight: 1.55,
            wordBreak: 'break-word',
          }}
        >
          {description}
        </div>
        <button
          type="button"
          onClick={this.handleReset}
          style={{
            marginTop: 4,
            padding: '8px 18px',
            borderRadius: 999,
            border: 'none',
            background: '#fa233b',
            color: '#ffffff',
            fontSize: 13,
            fontWeight: 600,
            cursor: 'pointer',
          }}
        >
          重试加载
        </button>
      </div>
    );
  }
}
