const storageMethods = new Set(['getItem', 'setItem', 'removeItem']);
const legacyStorageKeys = new Set(['sshClientSettings', 'terminalAppearance']);
const visibleAttributes = new Set(['aria-description', 'aria-label', 'label', 'placeholder', 'title']);
const technicalText = /^(?:SSH|SFTP|FTP|FTPS|GPU|CUDA|MiB(?: \/)?|°C|W)$/;

const storageKey = {
  meta: {
    type: 'problem',
    schema: [],
    messages: { prefix: 'Storage keys must start with skd-.' },
  },
  create(context) {
    const { program, esTreeNodeToTSNodeMap } = context.sourceCode.parserServices;
    const checker = program.getTypeChecker();

    function isWorkspaceKey(type) {
      if (type.isUnion()) return type.types.every(isWorkspaceKey);
      if (type.isStringLiteral()) {
        return type.value.startsWith('skd-') || legacyStorageKeys.has(type.value);
      }
      return type.texts?.[0].startsWith('skd-') ?? false;
    }

    return {
      CallExpression(node) {
        const { callee, arguments: [key] } = node;
        if (callee.type !== 'MemberExpression' || !key || key.type === 'SpreadElement') return;
        const object = callee.object.type === 'MemberExpression' ? callee.object.property : callee.object;
        if (!['localStorage', 'sessionStorage'].includes(object.name ?? object.value)) return;
        const method = callee.computed ? callee.property.value : callee.property.name;
        if (!storageMethods.has(method)) return;
        const type = checker.getTypeAtLocation(esTreeNodeToTSNodeMap.get(key));
        if (!isWorkspaceKey(type)) context.report({ node: key, messageId: 'prefix' });
      },
    };
  },
};

const translatedJsx = {
  meta: {
    type: 'problem',
    schema: [],
    messages: { translate: 'Use a translation key for user-facing JSX text.' },
  },
  create(context) {
    function checkText(node) {
      if (typeof node?.value !== 'string') return;
      const text = node.value.trim();
      const element = node.parent.type === 'JSXExpressionContainer' ? node.parent.parent : node.parent;
      if (['code', 'kbd', 'ContextMenuShortcut'].includes(element.openingElement?.name.name)) return;
      if (/\p{L}/u.test(text) && !technicalText.test(text)) {
        context.report({ node, messageId: 'translate' });
      }
    }

    return {
      JSXText: checkText,
      JSXAttribute(node) {
        if (!visibleAttributes.has(node.name.name)) return;
        checkText(node.value?.type === 'JSXExpressionContainer' ? node.value.expression : node.value);
      },
      'JSXElement > JSXExpressionContainer > Literal, JSXFragment > JSXExpressionContainer > Literal': checkText,
    };
  },
};

export default { rules: { 'storage-key-prefix': storageKey, 'translated-jsx': translatedJsx } };
