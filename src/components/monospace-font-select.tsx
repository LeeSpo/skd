import { useTranslation } from 'react-i18next';
import { Label } from './ui/label';
import { Select, SelectContent, SelectGroup, SelectItem, SelectLabel, SelectTrigger, SelectValue } from './ui/select';

const DEFAULT_VALUE = 'system';
const LOCAL_PREFIX = 'local:';

interface MonospaceFontSelectProps {
  id: string;
  label: string;
  selected?: string;
  installedFonts: string[] | null;
  onChange: (name: string | undefined) => void;
}

export function MonospaceFontSelect({ id, label, selected, installedFonts, onChange }: MonospaceFontSelectProps) {
  const { t } = useTranslation();
  const matchingFamily = selected && installedFonts?.find((font) => font.toLowerCase() === selected.toLowerCase());
  const selectedValue = selected ? LOCAL_PREFIX + (matchingFamily || selected) : DEFAULT_VALUE;

  return (
    <div className="space-y-2">
      <Label htmlFor={id}>{label}</Label>
      <Select
        value={selectedValue}
        onValueChange={(value) => onChange(value === DEFAULT_VALUE ? undefined : value.slice(LOCAL_PREFIX.length))}
      >
        <SelectTrigger id={id}>
          <SelectValue />
        </SelectTrigger>
        <SelectContent>
          <SelectItem value={DEFAULT_VALUE}>{t('settings.fonts.systemMultilingual')}</SelectItem>
          {selected && !matchingFamily && (
            <SelectItem value={selectedValue} disabled>
              {installedFonts ? t('settings.fonts.unavailable', { font: selected }) : selected}
            </SelectItem>
          )}
          {installedFonts && installedFonts.length > 0 && (
            <SelectGroup>
              <SelectLabel>{t('settings.fonts.installedMonospace')}</SelectLabel>
              {installedFonts.map((font) => (
                <SelectItem key={font} value={LOCAL_PREFIX + font}>{font}</SelectItem>
              ))}
            </SelectGroup>
          )}
        </SelectContent>
      </Select>
    </div>
  );
}
