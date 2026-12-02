import { cn } from '@/lib/utils';

interface BrandLogoProps {
  size?: 'sm' | 'md' | 'lg';
  showWordmark?: boolean;
  showTagline?: boolean;
  subtitle?: string;
  className?: string;
}

const SIZE_CLASSES = {
  sm: 'h-8 w-8 p-1 rounded-lg',
  md: 'h-9 w-9 p-1 rounded-lg',
  lg: 'h-11 w-11 p-1.5 rounded-xl',
} as const;

export function BrandLogo({
  size = 'md',
  showWordmark = false,
  showTagline = false,
  subtitle,
  className,
}: BrandLogoProps) {
  return (
    <div className={cn('flex items-center gap-2.5', className)}>
      <div
        className={cn(
          'flex shrink-0 items-center justify-center border border-border/80 bg-white shadow-2xs',
          SIZE_CLASSES[size],
        )}
      >
        <img
          src="/tymvex-logo.png"
          alt="Tymvex"
          className="h-full w-full object-contain"
          draggable={false}
        />
      </div>
      {showWordmark && (
        <div className="min-w-0 leading-tight">
          <p className="text-sm font-semibold tracking-tight text-foreground">Tymvex</p>
          {showTagline ? (
            <p className="mt-0.5 text-xs text-muted-foreground">
              Track Time. Manage Work. Stay in Sync.
            </p>
          ) : subtitle ? (
            <p className="mt-0.5 text-[11px] text-muted-foreground">{subtitle}</p>
          ) : null}
        </div>
      )}
    </div>
  );
}
